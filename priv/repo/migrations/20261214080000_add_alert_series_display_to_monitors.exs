defmodule Trifle.Repo.Migrations.AddAlertSeriesDisplayToMonitors do
  use Ecto.Migration

  def change do
    alter table(:monitors) do
      add :alert_series_display, :map, default: %{}, null: false
    end
  end
end
