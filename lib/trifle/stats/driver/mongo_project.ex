defmodule Trifle.Stats.Driver.MongoProject do
  @moduledoc """
  MongoDB driver for Trifle.Stats scoped by project reference.

  Mirrors the core Mongo driver while ensuring every query, index, and
  upsert is filtered by the provided `reference`.
  """

  require Logger

  defstruct connection: nil,
            client: Mongo,
            bulk_writer: Mongo.BulkWrite,
            reference: nil,
            collection_name: "trifle_stats",
            separator: "::",
            write_concern: 1,
            joined_identifier: :partial,
            expire_after: nil,
            bulk_write: true

  @doc """
  Create a new MongoDB project driver instance.
  """
  def new(
        connection,
        reference,
        collection_name \\ "trifle_stats",
        separator \\ "::",
        write_concern \\ 1,
        joined_identifier \\ :partial,
        expire_after \\ nil,
        bulk_write \\ true
      ) do
    identifier_mode = normalize_joined_identifier(joined_identifier)

    %__MODULE__{
      connection: connection,
      reference: reference,
      collection_name: collection_name,
      separator: separator,
      write_concern: write_concern,
      joined_identifier: identifier_mode,
      expire_after: expire_after,
      bulk_write: bulk_write
    }
  end

  @doc """
  Build a driver from configuration.
  """
  def from_config(connection, reference, %Trifle.Stats.Configuration{} = config) do
    collection_name =
      Trifle.Stats.Configuration.driver_option(config, :collection_name, "trifle_stats")

    joined_identifier =
      Trifle.Stats.Configuration.driver_option(config, :joined_identifier, :partial)

    expire_after = Trifle.Stats.Configuration.driver_option(config, :expire_after, nil)
    bulk_write = Trifle.Stats.Configuration.driver_option(config, :bulk_write, true)

    new(
      connection,
      reference,
      collection_name,
      config.separator,
      1,
      joined_identifier,
      expire_after,
      bulk_write
    )
  end

  @doc """
  Setup MongoDB collections and indexes (reference scoped).
  """
  def setup!(
        connection,
        collection_name \\ "trifle_stats",
        joined_identifier \\ :partial,
        expire_after \\ nil
      ) do
    Mongo.create(connection, collection_name)
    identifier_mode = normalize_joined_identifier(joined_identifier)

    indexes =
      case identifier_mode do
        :full ->
          [%{"key" => %{"reference" => 1, "key" => 1}, "unique" => true}]

        :partial ->
          [%{"key" => %{"reference" => 1, "key" => 1, "at" => -1}, "unique" => true}]

        nil ->
          [
            %{
              "key" => %{"reference" => 1, "key" => 1, "granularity" => 1, "at" => -1},
              "unique" => true
            }
          ]
      end

    indexes =
      if expire_after do
        indexes ++ [%{"key" => %{"expire_at" => 1}, "expireAfterSeconds" => 0}]
      else
        indexes
      end

    Mongo.create_indexes(connection, collection_name, indexes)
    :ok
  rescue
    e -> {:error, e}
  end

  def setup_from_config!(connection, %Trifle.Stats.Configuration{} = config) do
    collection_name =
      Trifle.Stats.Configuration.driver_option(config, :collection_name, "trifle_stats")

    joined_identifier =
      Trifle.Stats.Configuration.driver_option(config, :joined_identifier, :partial)

    expire_after = Trifle.Stats.Configuration.driver_option(config, :expire_after, nil)

    setup!(connection, collection_name, joined_identifier, expire_after)
  end

  def inc(keys, values, driver),
    do: write_updates(Trifle.Stats.Writes.raw(:inc, keys, values), driver)

  def set(keys, values, driver),
    do: write_updates(Trifle.Stats.Writes.raw(:set, keys, values), driver)

  def batch_flush?(_driver), do: true

  def write_updates(rows, driver) do
    operations =
      Enum.map(rows, fn row ->
        data = Trifle.Stats.Packer.pack(%{data: row.values})

        filter =
          row.key
          |> identifier_for(driver)
          |> convert_keys_to_strings()
          |> with_reference_scope(driver)

        expire_at =
          if driver.expire_after,
            do: DateTime.add(row.key.at, driver.expire_after, :second),
            else: nil

        update = build_update("$" <> Atom.to_string(row.operation), data, expire_at)
        %{update_many: %{filter: filter, update: update, upsert: true}}
      end)

    if driver.bulk_write do
      Trifle.Stats.Driver.MongoBatch.write(driver.bulk_writer, driver, operations)
    else
      Enum.reduce_while(operations, :ok, fn %{update_many: op}, _ ->
        case driver.client.update_many(
               driver.connection,
               driver.collection_name,
               op.filter,
               op.update,
               upsert: true
             ) do
          {:error, _} = error -> {:halt, error}
          result -> {:cont, result}
        end
      end)
    end
  end

  def get(keys, driver) do
    identifiers =
      Enum.map(keys, fn %Trifle.Stats.Nocturnal.Key{} = key ->
        key
        |> identifier_for(driver)
        |> convert_keys_to_strings()
        |> with_reference_scope(driver)
      end)

    data =
      fetch_documents(identifiers, driver)
      |> Enum.reduce(%{}, fn d, acc ->
        temp_key =
          case driver.joined_identifier do
            :full ->
              %Trifle.Stats.Nocturnal.Key{key: d["key"]}

            :partial ->
              %Trifle.Stats.Nocturnal.Key{
                key: d["key"],
                at: parse_timestamp_from_mongo(d["at"])
              }

            nil ->
              %Trifle.Stats.Nocturnal.Key{
                key: d["key"],
                granularity: d["granularity"],
                at: parse_timestamp_from_mongo(d["at"])
              }
          end

        simple_identifier = simple_identifier_for(temp_key, driver)

        Map.put(acc, simple_identifier, extract_mongo_data(d))
      end)

    Enum.map(keys, fn %Trifle.Stats.Nocturnal.Key{} = key ->
      simple_identifier = simple_identifier_for(key, driver)
      Map.get(data, simple_identifier, %{})
    end)
  end

  defp fetch_documents(identifiers, driver, retries_left \\ 1)
  defp fetch_documents([], _driver, _retries_left), do: []

  defp fetch_documents(identifiers, driver, retries_left) do
    # A single batch avoids `getMore` for this lookup-heavy query path and
    # significantly reduces cursor-not-found failures in production.
    find_opts = [single_batch: true, batch_size: max(length(identifiers), 1)]

    case driver.client.find(
           driver.connection,
           driver.collection_name,
           %{"$or" => identifiers},
           find_opts
         ) do
      {:error, error} ->
        handle_fetch_error(error, identifiers, driver, retries_left)

      stream ->
        try do
          Enum.to_list(stream)
        rescue
          error ->
            handle_fetch_error(error, identifiers, driver, retries_left)
        end
    end
  end

  defp handle_fetch_error(error, identifiers, driver, retries_left) do
    if retries_left > 0 and cursor_not_found_error?(error) do
      Logger.warning(fn ->
        "[MongoProject] cursor not found while loading stats, retrying query once: #{inspect(error)}"
      end)

      fetch_documents(identifiers, driver, retries_left - 1)
    else
      raise_fetch_error(error)
    end
  end

  defp cursor_not_found_error?(%Mongo.Error{code: 43}), do: true
  defp cursor_not_found_error?({:error, %Mongo.Error{code: 43}}), do: true

  defp cursor_not_found_error?(%ArgumentError{message: message}) when is_binary(message) do
    String.contains?(message, "Cursor not found")
  end

  defp cursor_not_found_error?(_), do: false

  defp raise_fetch_error(%{__struct__: _} = exception), do: raise(exception)
  defp raise_fetch_error({:error, %{__struct__: _} = exception}), do: raise(exception)

  defp raise_fetch_error(other),
    do: raise(RuntimeError, "Mongo stats fetch failed: #{inspect(other)}")

  def ping(%Trifle.Stats.Nocturnal.Key{} = key, values, driver) do
    if driver.joined_identifier do
      []
    else
      packed_data = Trifle.Stats.Packer.pack(%{data: values, at: key.at})

      identifier =
        key
        |> identifier_for(driver)
        |> convert_keys_to_strings()
        |> with_reference_scope(driver)

      filter = Map.take(identifier, ["key", "reference"])
      update = %{"$set" => packed_data}

      expire_at =
        if driver.expire_after, do: DateTime.add(key.at, driver.expire_after, :second), else: nil

      update =
        if expire_at do
          Map.put(update, "$set", Map.merge(update["$set"], %{expire_at: expire_at}))
        else
          update
        end

      driver.client.update_many(driver.connection, driver.collection_name, filter, update,
        upsert: true
      )

      :ok
    end
  end

  def scan(%Trifle.Stats.Nocturnal.Key{} = key, driver) do
    if driver.joined_identifier do
      []
    else
      identifier =
        key
        |> identifier_for(driver)
        |> convert_keys_to_strings()
        |> with_reference_scope(driver)

      filter = Map.take(identifier, ["key", "reference"])
      options = [sort: %{at: -1}, limit: 1]

      case driver.client.find(driver.connection, driver.collection_name, filter, options)
           |> Enum.to_list() do
        [] ->
          []

        [doc] ->
          at =
            case doc["at"] do
              timestamp when is_number(timestamp) -> DateTime.from_unix!(timestamp)
              %DateTime{} = dt -> dt
              _ -> DateTime.utc_now()
            end

          unpacked_data =
            Trifle.Stats.Packer.unpack(Map.drop(doc, ["_id", "key", "granularity", "reference"]))

          [at, unpacked_data]
      end
    end
  end

  defp build_update(operation, data, expire_at) do
    if operation == "$set" && expire_at do
      %{operation => Map.put(data, :expire_at, expire_at)}
    else
      base = %{operation => data}

      if expire_at do
        Map.put(base, "$set", %{expire_at: expire_at})
      else
        base
      end
    end
  end

  defp convert_keys_to_strings(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      value = if is_map(v) and not is_struct(v), do: convert_keys_to_strings(v), else: v
      Map.put(acc, key, value)
    end)
  end

  defp with_reference_scope(filter, driver) do
    Map.put(filter, "reference", driver.reference)
  end

  defp parse_timestamp_from_mongo(timestamp_value) do
    case timestamp_value do
      %DateTime{} = dt ->
        dt

      %NaiveDateTime{} = ndt ->
        DateTime.from_naive!(ndt, "Etc/UTC")

      %{__struct__: _} = struct ->
        case Map.get(struct, :utc) do
          ms when is_integer(ms) -> DateTime.from_unix!(ms, :millisecond)
          _ -> struct
        end

      timestamp when is_integer(timestamp) ->
        DateTime.from_unix!(timestamp)

      time_str when is_binary(time_str) ->
        case DateTime.from_iso8601(time_str) do
          {:ok, dt, _} ->
            dt

          {:error, _} ->
            case Integer.parse(time_str) do
              {value, ""} -> DateTime.from_unix!(value)
              _ -> time_str
            end
        end

      val ->
        val
    end
  end

  defp identifier_for(%Trifle.Stats.Nocturnal.Key{} = key, driver) do
    case driver.joined_identifier do
      :full ->
        Trifle.Stats.Nocturnal.Key.identifier(key, driver.separator)

      :partial ->
        key_without_at = %{key | at: nil}

        key_without_at
        |> Trifle.Stats.Nocturnal.Key.identifier(driver.separator)
        |> maybe_put_at(key.at)

      nil ->
        Trifle.Stats.Nocturnal.Key.identifier(key, driver.separator, nil)
    end
  end

  defp simple_identifier_for(%Trifle.Stats.Nocturnal.Key{} = key, driver) do
    case driver.joined_identifier do
      :full ->
        Trifle.Stats.Nocturnal.Key.simple_identifier(key, driver.separator)

      :partial ->
        key_without_at = %{key | at: nil}

        key_without_at
        |> Trifle.Stats.Nocturnal.Key.simple_identifier(driver.separator)
        |> maybe_put_at(timestamp_for_identifier(key.at))

      nil ->
        Trifle.Stats.Nocturnal.Key.simple_identifier(key, driver.separator, nil)
    end
  end

  defp maybe_put_at(map, nil), do: map
  defp maybe_put_at(map, value), do: Map.put(map, :at, value)

  defp timestamp_for_identifier(nil), do: nil
  defp timestamp_for_identifier(%DateTime{} = dt), do: DateTime.to_unix(dt)

  defp timestamp_for_identifier(%NaiveDateTime{} = ndt),
    do: ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  defp timestamp_for_identifier(%{__struct__: _} = struct) do
    case Map.get(struct, :utc) do
      ms when is_integer(ms) -> DateTime.from_unix!(ms, :millisecond) |> DateTime.to_unix()
      _ -> struct
    end
  end

  defp timestamp_for_identifier(value), do: value

  defp normalize_mongo_data(nil), do: %{}

  defp normalize_mongo_data(%{} = data) when not is_struct(data) do
    Enum.reduce(data, %{}, fn {k, v}, acc ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      value = if is_map(v) and not is_struct(v), do: normalize_mongo_data(v), else: v
      Map.put(acc, key, value)
    end)
  end

  defp normalize_mongo_data(other), do: other

  defp extract_mongo_data(%{} = doc) do
    case Map.get(doc, "data") do
      %{} = data ->
        data |> normalize_mongo_data() |> Trifle.Stats.Packer.decode_tree()

      nil ->
        doc
        |> Enum.reduce(%{}, fn {key, value}, acc ->
          if is_binary(key) and String.starts_with?(key, "data.") do
            Map.put(acc, String.replace_prefix(key, "data.", ""), value)
          else
            acc
          end
        end)
        |> Trifle.Stats.Packer.unpack()

      other ->
        other
    end
  end

  defp normalize_joined_identifier(nil), do: nil
  defp normalize_joined_identifier(:full), do: :full
  defp normalize_joined_identifier("full"), do: :full
  defp normalize_joined_identifier(:partial), do: :partial
  defp normalize_joined_identifier("partial"), do: :partial

  defp normalize_joined_identifier(value) do
    raise ArgumentError,
          "joined_identifier must be nil, :full, \"full\", :partial, or \"partial\", got: #{inspect(value)}"
  end
end
