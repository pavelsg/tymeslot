defmodule Tymeslot.Repo.Migrations.AddProvisionedLogoProvenance do
  @moduledoc "Tracks the original bytes and installed path of a project logo."

  use Ecto.Migration

  @doc "Adds optional provenance without changing existing dashboard logos."
  @spec change() :: term()
  def change do
    alter table(:theme_customizations) do
      add(:logo_source_sha256, :string, size: 64)
      add(:installed_logo_path, :text)
    end
  end
end
