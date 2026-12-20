defmodule Tymeslot.Repo.Migrations.AddManagedKeyToCalendarIntegrations do
  @moduledoc "Adds the optional operator key without claiming any existing integration."

  use Ecto.Migration

  @doc "Adds a nullable key with no default, so existing rows stay untouched."
  @spec change() :: term()
  def change do
    alter table(:calendar_integrations) do
      add(:managed_key, :string)
    end
  end
end
