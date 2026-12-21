defmodule Tymeslot.Infrastructure.DataDirectory do
  @moduledoc """
  Resolves the persistent application state directory for a running release.

  The operator chooses an absolute path before running any release command so
  that the shell and runtime configuration resolve the same files from any
  working directory. Existing container installations use `/app/data`.
  """

  alias Tymeslot.AppEnv

  @default "/app/data"

  @doc "Returns the configured absolute data directory or the container default."
  @spec path!() :: Path.t()
  def path! do
    case AppEnv.get_system_env("TYMESLOT_DATA_DIR") do
      path when path in [nil, ""] -> @default
      "/" <> _rest = path -> path
      _relative -> raise ArgumentError, "TYMESLOT_DATA_DIR must be an absolute path"
    end
  end
end
