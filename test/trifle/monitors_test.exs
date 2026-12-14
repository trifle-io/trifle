defmodule Trifle.MonitorsTest do
  use Trifle.DataCase

  import Trifle.BillingFixtures

  alias Trifle.AccountsFixtures
  alias Trifle.Monitors
  alias Trifle.Monitors.{Alert, Monitor}
  alias Trifle.Monitors.Jobs.EvaluateMonitor
  alias Trifle.Organizations
  alias Trifle.Integrations.{DiscordChannel, DiscordInstallation, SlackChannel, SlackInstallation}
  alias Trifle.Repo
  alias Trifle.Stats.Source

  setup do
    user = AccountsFixtures.user_fixture()

    {:ok, organization, membership} =
      Organizations.create_organization_with_owner(%{name: "Acme Inc"}, user)

    app_entitlement_fixture(organization)

    {:ok, database} =
      Organizations.create_database_for_org(organization, %{
        display_name: "Primary DB",
        driver: "sqlite",
        file_path: "metrics.sqlite"
      })

    %{user: user, organization: organization, membership: membership, database: database}
  end

  describe "monitors" do
    test "scheduled alerts evaluate only matching wildcard series", %{
      user: user,
      membership: membership,
      organization: organization
    } do
      database = Trifle.OrganizationsFixtures.database_fixture(%{organization: organization})
      {:ok, _} = Organizations.setup_database(database)

      monitor =
        monitor_fixture(user, membership, database, %{
          "alert_metric_key" => "duration/#{Ecto.UUID.generate()}",
          "alert_metric_path" => "duration.*",
          "alert_granularity" => "1m",
          "status" => "paused"
        })

      [{:ok, quick}, {:ok, slow}, {:ok, missing}] =
        for {operator, value, threshold, status} <- [
              {:in, "quick", 1000, :passed},
              {:not_in, "quick", 5000, :passed},
              {:in, "missing", 1000, :alerted}
            ] do
          Monitors.create_alert(monitor, membership, %{
            status: status,
            settings: %{
              threshold_value: threshold,
              wildcard_filter_operator: operator,
              wildcard_filter_values: [value]
            }
          })
        end

      config = database |> Source.from_database() |> Source.stats_config()
      config = %{config | buffer_enabled: false, storage: nil}
      now = DateTime.utc_now()

      for sample_at <- [DateTime.add(now, -60, :second), now] do
        assert {:ok, _} =
                 Trifle.Stats.track(
                   monitor.alert_metric_key,
                   sample_at,
                   %{"duration" => %{"quick" => 100, "slow" => 10_000}},
                   config
                 )
      end

      assert :ok = EvaluateMonitor.perform(%Oban.Job{args: %{"monitor_id" => monitor.id}})
      assert [execution] = Monitors.list_recent_executions(monitor)

      evaluations = Map.new(execution.details["evaluations"], &{&1["alert_id"], &1})

      assert %{"triggered" => false, "targets" => [%{"source_path" => "duration.quick"}]} =
               evaluations[quick.id]

      assert %{"triggered" => true, "targets" => [%{"source_path" => "duration.slow"}]} =
               evaluations[slow.id]

      assert %{"status" => "skipped", "targets" => []} = evaluations[missing.id]
      assert Monitors.get_alert!(monitor, missing.id).status == :alerted
      assert Monitors.get_alert!(monitor, missing.id).last_evaluated_at == nil
      assert [%{"alert_id" => alert_id, "event" => "triggered"}] = execution.details["deliveries"]
      assert alert_id == slow.id
    end

    test "scheduled alert emails list matching series by alias and priority", %{
      user: user,
      membership: membership,
      organization: organization
    } do
      database = Trifle.OrganizationsFixtures.database_fixture(%{organization: organization})
      {:ok, _} = Organizations.setup_database(database)

      monitor =
        monitor_fixture(user, membership, database, %{
          "alert_metric_key" => "errors/#{Ecto.UUID.generate()}",
          "alert_metric_path" => "customers.*",
          "alert_granularity" => "1m",
          "alert_series_display" => %{
            "series_aliases" => %{"55" => "Amazon", "2" => "Google", "4" => "Unmatched"},
            "series_priority" => ["Google"],
            "series_priority_last" => ["Amazon"]
          },
          "delivery_media" => [%{"medium" => "file_csv"}]
        })

      {:ok, _alert} =
        Monitors.create_alert(monitor, membership, %{
          settings: %{threshold_value: 10, wildcard_filter_values: ["55", "2"]}
        })

      config = database |> Source.from_database() |> Source.stats_config()
      config = %{config | buffer_enabled: false, storage: nil}
      now = DateTime.utc_now()

      for sample_at <- [DateTime.add(now, -60, :second), now] do
        assert {:ok, _} =
                 Trifle.Stats.track(
                   monitor.alert_metric_key,
                   sample_at,
                   %{"customers" => %{"55" => 12, "2" => 13, "4" => 14}},
                   config
                 )
      end

      assert :ok = EvaluateMonitor.perform(%Oban.Job{args: %{"monitor_id" => monitor.id}})

      assert_received {:email, %Swoosh.Email{to: [{_, "alerts@example.com"}], text_body: body}}

      assert body =~ ~r/• Google.*• Amazon/s
      refute body =~ "Unmatched"
      refute body =~ "customers.55"

      assert [execution] = Monitors.list_recent_executions(monitor)

      assert [
               %{
                 "targets" => [
                   %{"name" => "Google", "source_path" => "customers.2"},
                   %{"name" => "Amazon", "source_path" => "customers.55"}
                 ]
               }
             ] = execution.details["evaluations"]
    end

    test "list_monitors_for_membership/3 returns monitors for membership", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      assert [result] = Monitors.list_monitors_for_membership(user, membership)
      assert result.id == monitor.id
    end

    test "get_monitor_for_membership!/3 retrieves monitor scoped to membership", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      result = Monitors.get_monitor_for_membership!(membership, monitor.id)
      assert result.id == monitor.id
    end

    test "create_monitor_for_membership/3 persists alert monitor", %{
      user: user,
      membership: membership,
      database: database
    } do
      attrs = %{
        "name" => "Error Spike",
        "type" => "alert",
        "description" => "Alerts when error count spikes",
        "alert_metric_key" => "errors.total",
        "alert_metric_path" => "$.service.api",
        "alert_timeframe" => "30m",
        "alert_granularity" => "5m",
        "delivery_channels" => [
          %{"channel" => "email", "label" => "On-call", "target" => "oncall@example.com"}
        ],
        "source_type" => "database",
        "source_id" => database.id
      }

      assert {:ok, %Monitor{} = monitor} =
               Monitors.create_monitor_for_membership(user, membership, attrs)

      assert monitor.name == "Error Spike"
      assert monitor.alert_metric_key == "errors.total"
      assert [%{"path" => "$.service.api", "kind" => "path"}] = monitor.alert_series
      assert monitor.delivery_channels |> List.first() |> Map.get(:target) == "oncall@example.com"
      assert monitor.organization_id == membership.organization_id
      assert monitor.source_type == :database
      assert monitor.source_id == database.id
      assert monitor.user_id == user.id
      refute monitor.locked
      assert monitor.alert_notify_every == 1
      assert Monitors.delivery_media_types_from_media(monitor.delivery_media) == [:pdf]
    end

    test "create_monitor_for_membership/3 returns error changeset when data invalid", %{
      user: user,
      membership: membership
    } do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Monitors.create_monitor_for_membership(user, membership, %{})

      refute changeset.valid?
      assert %{name: ["can't be blank"]} = errors_on(changeset)
    end

    test "update_monitor_for_membership/3 modifies an existing monitor", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      assert {:ok, %Monitor{} = updated} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 name: "Latency Guard",
                 delivery_media: [%{medium: :png_dark}]
               })

      assert updated.name == "Latency Guard"
      assert Monitors.delivery_media_types_from_media(updated.delivery_media) == [:png_dark]
    end

    test "update_monitor_for_membership/3 returns forbidden when monitor locked for non owner", %{
      user: user,
      membership: membership,
      organization: organization,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, monitor} =
        Monitors.update_monitor_for_membership(monitor, membership, %{locked: true})

      other_user = AccountsFixtures.user_fixture()

      {:ok, other_membership} =
        Organizations.create_membership(organization, other_user, "member")

      assert {:error, :forbidden} =
               Monitors.update_monitor_for_membership(monitor, other_membership, %{
                 name: "Blocked"
               })
    end

    test "update_monitor_for_membership/3 allows owner to modify when locked", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, monitor} =
        Monitors.update_monitor_for_membership(monitor, membership, %{locked: true})

      assert {:ok, %Monitor{} = updated} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 description: "Still editable"
               })

      assert updated.description == "Still editable"
      assert updated.locked
    end

    test "update_monitor_for_membership/3 updates alert notification cadence", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      assert {:ok, %Monitor{} = updated} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 alert_notify_every: 5
               })

      assert updated.alert_notify_every == 5
    end

    test "update_monitor_for_membership/3 persists alert series and derives legacy path", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      attrs = %{
        alert_series: [
          %{"kind" => "path", "path" => "$.incoming.*", "visible" => false},
          %{"kind" => "path", "path" => "$.outgoing.*", "visible" => false},
          %{
            "kind" => "expression",
            "expression" => "a - b",
            "label" => "delta",
            "visible" => true
          }
        ]
      }

      assert {:ok, %Monitor{} = updated} =
               Monitors.update_monitor_for_membership(monitor, membership, attrs)

      assert length(updated.alert_series) == 3
      assert updated.alert_metric_path in [nil, ""]
      assert List.last(updated.alert_series)["expression"] == "a - b"
    end

    test "update_monitor_for_membership/3 rejects out of range alert cadence", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      assert {:error, %Ecto.Changeset{} = changeset} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 alert_notify_every: 0
               })

      assert "must be greater than or equal to 1" in errors_on(changeset).alert_notify_every

      assert {:error, %Ecto.Changeset{} = changeset} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 alert_notify_every: 101
               })

      assert "must be less than or equal to 100" in errors_on(changeset).alert_notify_every
    end

    test "delete_monitor_for_membership/2 removes monitor", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      assert {:ok, %Monitor{}} = Monitors.delete_monitor_for_membership(monitor, membership)

      assert_raise Ecto.NoResultsError, fn ->
        Monitors.get_monitor_for_membership!(membership, monitor.id)
      end
    end

    test "delete_monitor_for_membership/2 removes associated alerts", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, _alert} =
        Monitors.create_alert(monitor, membership, %{
          "analysis_strategy" => "range",
          "settings" => %{
            "range_min_value" => "10",
            "range_max_value" => "20"
          }
        })

      assert {:ok, %Monitor{}} = Monitors.delete_monitor_for_membership(monitor, membership)

      refute Repo.get_by(Alert, monitor_id: monitor.id)
    end

    test "delete_monitor_for_membership/2 returns forbidden when monitor locked for another member",
         %{
           user: user,
           membership: membership,
           organization: organization,
           database: database
         } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, monitor} =
        Monitors.update_monitor_for_membership(monitor, membership, %{locked: true})

      other_user = AccountsFixtures.user_fixture()

      {:ok, other_membership} =
        Organizations.create_membership(organization, other_user, "member")

      assert {:error, :forbidden} =
               Monitors.delete_monitor_for_membership(monitor, other_membership)
    end

    test "create_alert/3 returns forbidden when monitor locked for another member", %{
      user: user,
      membership: membership,
      organization: organization,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, monitor} =
        Monitors.update_monitor_for_membership(monitor, membership, %{locked: true})

      other_user = AccountsFixtures.user_fixture()

      {:ok, other_membership} =
        Organizations.create_membership(organization, other_user, "member")

      params = %{
        "analysis_strategy" => "threshold",
        "settings" => %{"threshold_direction" => "above", "threshold_value" => "10"}
      }

      assert {:error, :forbidden} = Monitors.create_alert(monitor, other_membership, params)
    end
  end

  describe "delivery options" do
    test "delivery_options_for_membership/1 includes organization members", %{
      membership: membership,
      user: user
    } do
      options = Monitors.delivery_options_for_membership(membership)

      assert Enum.any?(options, fn option -> option.handle == "email#" <> user.email end)
    end

    test "delivery_channels_from_handles/2 builds channel maps", %{
      membership: membership,
      organization: organization,
      user: user
    } do
      installation =
        %SlackInstallation{}
        |> SlackInstallation.changeset(%{
          organization_id: organization.id,
          team_id: "T123",
          team_name: "Trifle Team",
          reference: "slack_trifle",
          bot_access_token: "xoxb-test",
          installed_by_user_id: user.id
        })
        |> Repo.insert!()

      channel =
        %SlackChannel{}
        |> SlackChannel.changeset(%{
          slack_installation_id: installation.id,
          channel_id: "C456",
          name: "robots",
          channel_type: "public_channel",
          enabled: true
        })
        |> Repo.insert!()

      discord_installation =
        %DiscordInstallation{}
        |> DiscordInstallation.changeset(%{
          organization_id: organization.id,
          guild_id: "12345",
          guild_name: "Discord Ops",
          reference: "discord_ops",
          installed_by_user_id: user.id
        })
        |> Repo.insert!()

      discord_channel =
        %DiscordChannel{}
        |> DiscordChannel.changeset(%{
          discord_installation_id: discord_installation.id,
          channel_id: "1234567890",
          name: "ops",
          channel_type: "text",
          enabled: true
        })
        |> Repo.insert!()

      handles = [
        "email#" <> user.email,
        "slack_#{installation.reference}##{channel.name}",
        "discord_#{discord_installation.reference}##{discord_channel.name}"
      ]

      {channels, invalid} =
        Monitors.delivery_channels_from_handles(handles, membership, [])

      assert invalid == []
      assert Enum.count(channels) == 3

      assert Enum.any?(channels, fn channel_map ->
               Map.get(channel_map, "target") == user.email
             end)

      slack_entry = Enum.find(channels, fn map -> Map.get(map, "channel") == "slack_webhook" end)
      assert slack_entry
      assert Map.get(slack_entry, "target") == channel.channel_id

      discord_entry =
        Enum.find(channels, fn map -> Map.get(map, "channel") == "discord_webhook" end)

      assert discord_entry
      assert Map.get(discord_entry, "target") == discord_channel.channel_id

      handles_roundtrip = Monitors.delivery_handles_from_channels(channels)
      assert Enum.sort(handles_roundtrip) == Enum.sort(handles)
    end
  end

  describe "monitor executions" do
    test "create_execution/2 stores trigger and list_recent_executions/2 fetches it", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, execution} =
        Monitors.create_execution(monitor, %{
          status: "triggered",
          summary: "Threshold breached",
          details: %{"threshold" => 120, "observed" => 145}
        })

      assert execution.monitor_id == monitor.id

      [recent] = Monitors.list_recent_executions(monitor)
      assert recent.id == execution.id
      assert recent.summary == "Threshold breached"
    end
  end

  describe "tenant boundaries on update" do
    test "a monitor cannot be moved to another organization", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      {:ok, other_org, _} =
        Organizations.create_organization_with_owner(
          %{name: "Other Org"},
          AccountsFixtures.user_fixture()
        )

      assert {:ok, updated} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 "name" => "Renamed",
                 "organization_id" => other_org.id
               })

      assert updated.name == "Renamed"
      assert updated.organization_id == membership.organization_id
    end

    test "a monitor cannot be linked to another organization's dashboard", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)

      stranger = AccountsFixtures.user_fixture()

      {:ok, other_org, other_membership} =
        Organizations.create_organization_with_owner(%{name: "Stranger Org"}, stranger)

      app_entitlement_fixture(other_org)

      {:ok, other_db} =
        Organizations.create_database_for_org(other_org, %{
          display_name: "Theirs",
          driver: "sqlite",
          file_path: "theirs.sqlite"
        })

      {:ok, foreign_dashboard} =
        Organizations.create_dashboard_for_membership(stranger, other_membership, %{
          "name" => "Theirs",
          "key" => "k",
          "source_type" => "database",
          "source_id" => other_db.id
        })

      assert {:error, %Ecto.Changeset{}} =
               Monitors.update_monitor_for_membership(monitor, membership, %{
                 "dashboard_id" => foreign_dashboard.id,
                 "source_type" => "database",
                 "source_id" => database.id
               })

      assert Repo.get!(Monitor, monitor.id).dashboard_id == monitor.dashboard_id
    end
  end

  describe "DispatchRunner.last_execution_map/3" do
    alias Trifle.Monitors.Jobs.DispatchRunner

    test "returns the newest execution per monitor, filtered by kind and status", %{
      user: user,
      membership: membership,
      database: database
    } do
      monitor = monitor_fixture(user, membership, database)
      other = monitor_fixture(user, membership, database, %{"name" => "Other"})
      silent = monitor_fixture(user, membership, database, %{"name" => "Silent"})

      at = fn minutes -> DateTime.add(~U[2026-01-01 00:00:00.000000Z], minutes, :minute) end

      for {mon, status, kind, minutes} <- [
            {monitor, "ok", "alert", 1},
            {monitor, "ok", "alert", 5},
            {monitor, "error", "alert", 9},
            {monitor, "ok", "report", 30},
            {other, "ok", "alert", 3}
          ] do
        {:ok, _} =
          Monitors.create_execution(mon, %{
            status: status,
            triggered_at: at.(minutes),
            details: %{"kind" => kind}
          })
      end

      ids = [monitor.id, other.id, silent.id]

      assert DispatchRunner.last_execution_map(ids, "alert") ==
               %{monitor.id => at.(9), other.id => at.(3)}

      assert DispatchRunner.last_execution_map(ids, "alert", ["ok"]) ==
               %{monitor.id => at.(5), other.id => at.(3)}

      assert DispatchRunner.last_execution_map(ids, "report") == %{monitor.id => at.(30)}

      # Only the monitors asked for are looked up.
      assert DispatchRunner.last_execution_map([other.id], "alert") == %{other.id => at.(3)}
      assert DispatchRunner.last_execution_map([], "alert") == %{}
    end
  end

  defp monitor_fixture(user, membership, database, attrs \\ %{}) do
    defaults = %{
      "name" => "Latency Watch",
      "type" => "alert",
      "description" => "Keeps an eye on API latency",
      "alert_metric_key" => "latency.p95",
      "alert_metric_path" => "$.global",
      "alert_timeframe" => "15m",
      "alert_granularity" => "5m",
      "delivery_channels" => [
        %{"channel" => "email", "label" => "Primary", "target" => "alerts@example.com"}
      ],
      "source_type" => "database",
      "source_id" => database.id
    }

    attrs = Map.merge(defaults, attrs)

    {:ok, monitor} = Monitors.create_monitor_for_membership(user, membership, attrs)

    monitor
  end
end
