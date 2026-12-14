defmodule TrifleApp.Components.DashboardWidgets.SeriesDisplayOptions do
  @moduledoc false

  alias TrifleApp.Components.DashboardWidgets.{SeriesAliases, SeriesOrder}

  def from_params(params, source, default_sort) do
    %{
      "series_sort" =>
        params
        |> Map.get("series_sort", Map.get(source, "series_sort"))
        |> SeriesOrder.normalize_mode(default_sort),
      "series_priority" => priority(params, source, "series_priority", "first")
    }
    |> put_priority_last(priority(params, source, "series_priority_last", "last"))
    |> SeriesAliases.put_aliases_from_param(params, source)
  end

  def validate_aliases(params) do
    if visual?(params) and SeriesAliases.visual_params_present?(params) do
      :ok
    else
      case SeriesAliases.parse_text(Map.get(params, "series_aliases")) do
        {:ok, _aliases} -> :ok
        {:error, message} -> {:error, message}
      end
    end
  end

  def remember_mode(options, params) do
    case Map.get(params, "series_display_mode") do
      mode when mode in ["raw", "visual"] ->
        Map.put(options, SeriesAliases.display_mode_key(), mode)

      _ ->
        options
    end
  end

  defp priority(params, source, key, group) do
    if visual?(params) and SeriesOrder.visual_params_present?(params) do
      SeriesOrder.normalize_priority_rows(
        Map.get(params, "series_priority_item", Map.get(params, "series_priority_item[]", [])),
        Map.get(params, "series_priority_group", Map.get(params, "series_priority_group[]", [])),
        group
      )
    else
      params
      |> Map.get(key, Map.get(source, key))
      |> SeriesOrder.normalize_priority()
    end
  end

  defp put_priority_last(options, []), do: options

  defp put_priority_last(options, priority),
    do: Map.put(options, "series_priority_last", priority)

  defp visual?(params), do: Map.get(params, "series_display_mode") != "raw"
end
