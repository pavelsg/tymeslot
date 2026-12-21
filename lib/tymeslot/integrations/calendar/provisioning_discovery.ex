defmodule Tymeslot.Integrations.Calendar.ProvisioningDiscovery do
  @moduledoc """
  Verifies a staged CalDAV connection and resolves its complete selection.

  Uses the owner's native connection and discovery quotas. The caller persists
  the returned selection after rechecking the integration and its owner.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.{
    CalendarEntry,
    CalendarIntegrationLockQueries,
    Connection,
    Selection
  }

  alias Tymeslot.Integrations.Calendar.CalDAV.Provider
  alias Tymeslot.Integrations.Calendar.Ics.Subscription
  alias Tymeslot.Integrations.Calendar.Orchestration.Workflows
  alias Tymeslot.Security.SsrfGuard
  alias Tymeslot.Utils.UriUtils

  @type connection :: %{
          required(:base_url) => String.t(),
          required(:username) => String.t(),
          required(:password) => String.t(),
          optional(:saved_base_url) => String.t() | nil
        }
  @type selection :: :all | [String.t()]
  @type failure :: :calendar_test_failed | :dependency_failed

  @doc """
  Probes the connection and verifies every requested path against the calendars
  the server currently offers. For a new integration `:all` selects everything
  returned by native discovery. Existing entries keep their blocking choices.
  """
  @spec verify(pos_integer(), connection(), selection(), [CalendarEntry.t()] | nil) ::
          {:ok, %{calendar_list: [CalendarEntry.t()], calendar_paths: [String.t()]}}
          | {:error, failure()}
  def verify(
        user_id,
        %{base_url: url, username: username, password: password} = config,
        requested,
        existing
      )
      when is_integer(user_id) and user_id > 0 and is_binary(url) and is_binary(username) and
             username != "" and is_binary(password) and password != "" and
             (is_list(existing) or is_nil(existing)) do
    with :ok <- outside_transaction(),
         {:ok, origin} <- https_origin(url),
         {:ok, selection} <- normalize_selection(requested, origin),
         {:ok, discovered} <- discover(user_id, config) do
      verified_selection(discovered, selection, origin, existing)
    else
      {:error, reason} -> {:error, failure_code(reason)}
    end
  rescue
    exception ->
      # Transport/adapter exceptions may carry a request, including credentials.
      Logger.warning("Provisioned CalDAV verification failed unexpectedly",
        error_type: exception.__struct__
      )

      {:error, :dependency_failed}
  end

  def verify(_user_id, _config, _requested, _existing), do: {:error, :calendar_test_failed}

  @doc "Verifies a staged event feed outside the write transaction, returning safe report codes."
  @spec verify_subscription(pos_integer(), String.t()) :: :ok | {:error, failure()}
  def verify_subscription(user_id, url) do
    with :ok <- outside_transaction(),
         {:ok, _message} <- Subscription.probe(url, user_id) do
      :ok
    else
      {:error, reason} -> {:error, failure_code(reason)}
    end
  rescue
    exception ->
      Logger.warning("Provisioned subscription verification failed unexpectedly",
        error_type: exception.__struct__
      )

      {:error, :dependency_failed}
  end

  defp outside_transaction do
    if CalendarIntegrationLockQueries.in_transaction?(),
      do: {:error, :dependency_failed},
      else: :ok
  end

  defp discover(user_id, %{base_url: url, username: username, password: password} = config) do
    probe_config = %{base_url: url, username: username, password: password}

    with :ok <- SsrfGuard.validate_port(url, saved: config[:saved_base_url]),
         :ok <- Provider.validate_config(probe_config),
         {:ok, _message} <- Connection.probe(:caldav, probe_config, {:user, user_id}),
         {:ok, %{calendars: discovered}} <-
           Workflows.discover_and_filter_calendars(:caldav, url, username, password, user_id,
             cache: false,
             skip_breaker: true
           ) do
      {:ok, discovered}
    end
  end

  defp failure_code({category, _message}) when category in [:rate_limited, :rate_limit],
    do: :dependency_failed

  defp failure_code(reason) when reason in [:dependency_failed, :unattributable],
    do: :dependency_failed

  defp failure_code(_reason), do: :calendar_test_failed

  @doc """
  Resolves a root-relative href or an absolute HTTPS href on the configured
  origin to its path. Rejects cross-origin paths and unexpected URL components.
  """
  @spec collection_path(String.t(), String.t()) :: {:ok, String.t()} | {:error, :invalid_path}
  def collection_path(base_url, href) do
    with {:ok, base_origin} <- https_origin(base_url), do: href_path(href, base_origin)
  end

  @doc "Returns the canonical host and port of an HTTPS CalDAV origin, independent of its path."
  @spec https_origin(term()) :: {:ok, {String.t(), 1..65_535}} | {:error, :invalid_path}
  def https_origin(url) when is_binary(url) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        {:ok, {String.downcase(host), port}}

      _invalid ->
        {:error, :invalid_path}
    end
  end

  def https_origin(_invalid), do: {:error, :invalid_path}

  defp href_path(href, {base_host, base_port}) when is_binary(href) do
    parse_href(String.trim(href), base_host, base_port)
  end

  defp href_path(_href, _origin), do: {:error, :invalid_path}

  # URI normalizes a network-path reference like "//host/path" so use its
  # original prefix to distinguish it from a same-origin path.
  defp parse_href("//" <> _href, _host, _port), do: {:error, :invalid_path}

  # The native matcher accepts decoded paths such as "/My Calendar/".
  # Keep that spelling for comparison without treating it as an absolute URL.
  defp parse_href("/" <> _relative = path, _host, _port) do
    if String.valid?(path) and not String.contains?(path, ["?", "#", "\\", "\n", "\r", <<0>>]),
      do: {:ok, path},
      else: {:error, :invalid_path}
  end

  defp parse_href(href, base_host, base_port) do
    case URI.new(href) do
      {:ok,
       %URI{
         scheme: "https",
         host: host,
         port: ^base_port,
         path: "/" <> _relative = path,
         userinfo: nil,
         query: nil,
         fragment: nil
       }}
      when is_binary(host) ->
        if String.downcase(host) == base_host, do: {:ok, path}, else: {:error, :invalid_path}

      _invalid ->
        {:error, :invalid_path}
    end
  end

  defp normalize_selection(:all, _origin), do: {:ok, :all}

  defp normalize_selection([_path | _rest] = paths, origin) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case href_path(path, origin) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, :invalid_path} = error -> {:halt, error}
      end
    end)
  end

  # Native CalDAV setup cannot leave an integration without a sync path.
  defp normalize_selection(_invalid, _origin), do: {:error, :invalid_path}

  defp verified_selection(discovered, requested, origin, existing) do
    entries =
      for %CalendarEntry{path: href} = entry <- discovered,
          {:ok, path} <- [href_path(href, origin)],
          do: {path, entry}

    if entries != [] and complete?(requested, entries) do
      calendar_list =
        entries
        |> Enum.map(fn {path, entry} -> %{entry | selected: selected?(requested, path)} end)
        |> Selection.carry_blocking_choices(existing)

      {:ok, Selection.calendar_list_attrs(calendar_list)}
    else
      {:error, :calendar_test_failed}
    end
  end

  defp complete?(:all, _entries), do: true

  defp complete?(requested, entries) do
    Enum.all?(requested, fn wanted ->
      Enum.any?(entries, fn {path, _entry} -> UriUtils.uri_safe_match?(path, wanted) end)
    end)
  end

  defp selected?(:all, _path), do: true
  defp selected?(requested, path), do: Enum.any?(requested, &UriUtils.uri_safe_match?(path, &1))
end
