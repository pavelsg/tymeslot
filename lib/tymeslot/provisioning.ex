defmodule Tymeslot.Provisioning do
  @moduledoc """
  Read-only preflight for a single operator-staged project declaration.

  A successful preflight returns the validated inputs. It neither provisions
  accounts nor promises they will still match database or provider state on
  apply. A writer must repeat ownership checks and use freshly verified logo
  bytes at its commit boundary.
  """

  alias Tymeslot.Provisioning.{Manifest, Preflight, Report, StagedFiles}

  @doc """
  Reads and validates every declared resource before any external operation.

  Both modes perform the same checks. With a valid mode, refusals carry a
  sanitized report. An invalid option list cannot identify a reporting mode.
  """
  @spec preflight_file(term(), term()) ::
          {:ok, Manifest.t()} | {:error, Report.t() | :invalid_options}
  def preflight_file(path, check: check) when is_boolean(check) do
    mode = if check, do: :check, else: :apply

    with {:ok, bytes} <- StagedFiles.read_manifest(path),
         {:ok, manifest} <- Manifest.decode(bytes) do
      Preflight.validate(manifest, path, mode)
    else
      {:error, :invalid_manifest} ->
        {:error, Report.manifest_error(nil, mode, :invalid_manifest)}

      {:error, project_id, code} ->
        {:error, Report.manifest_error(project_id, mode, code)}
    end
  end

  def preflight_file(_path, _options), do: {:error, :invalid_options}
end
