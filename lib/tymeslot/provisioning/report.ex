defmodule Tymeslot.Provisioning.Report do
  @moduledoc """
  Builds the result of one project provisioning invocation.

  Callers pass native outcomes and fixed error codes. The report owns the
  aggregate flags, the error list and the JSON framing, so a failed resource
  cannot hide a change already committed elsewhere. Invalid builder arguments
  raise a fixed error without inspecting them.
  """

  alias Tymeslot.Provisioning.Manifest
  alias Tymeslot.Security.FieldValidators.EmailValidator

  @errors ~w(invalid_manifest account_claim_conflict username_conflict username_rate_limited
             initial_hash_required unsupported_theme_option invalid_logo smtp_feature_disabled
             smtp_test_failed calendar_conflict calendar_reauth_required calendar_test_failed
             dependency_failed concurrent_change outcome_unknown)a
  @predictions [:would_create, :would_update]
  @commits [:created, :updated]

  @enforce_keys [:project_id, :mode]
  defstruct schema_version: 1,
            project_id: nil,
            mode: nil,
            ok: true,
            changed: false,
            changes_may_have_occurred: false,
            accounts: %{},
            errors: []

  @type mode :: :check | :apply
  @type error_code ::
          :invalid_manifest
          | :account_claim_conflict
          | :username_conflict
          | :username_rate_limited
          | :initial_hash_required
          | :unsupported_theme_option
          | :invalid_logo
          | :smtp_feature_disabled
          | :smtp_test_failed
          | :calendar_conflict
          | :calendar_reauth_required
          | :calendar_test_failed
          | :dependency_failed
          | :concurrent_change
          | :outcome_unknown
  @type prediction :: :would_create | :would_update
  @type outcome ::
          :unchanged
          | prediction()
          | :created
          | :updated
          | {:deferred, prediction()}
          | :blocked
          | {:failed | :failed_after_commit, error_code() | [error_code(), ...]}
  @type account_result :: %{
          page_published: boolean() | nil,
          resources: %{String.t() => outcome()}
        }
  @typep preflight_account :: %{page_published: boolean() | nil, resources: [String.t()]}
  @typep failure :: {String.t(), String.t(), error_code()}
  @typep error_entry :: %{account: String.t() | nil, resource: String.t(), code: error_code()}
  @typep account_entry :: %{
           booking: %{page_published: boolean() | nil},
           resources: %{
             String.t() => %{required(:status) => atom(), optional(:verification) => :deferred}
           }
         }
  @opaque t :: %__MODULE__{
            schema_version: 1,
            project_id: String.t() | nil,
            mode: mode(),
            ok: boolean(),
            changed: boolean(),
            changes_may_have_occurred: boolean(),
            accounts: %{String.t() => account_entry()},
            errors: [error_entry()]
          }

  @doc """
  Builds a whole-manifest failure with no account entries or changes.

  A missing or invalid project ID cannot safely identify the run and is
  represented by JSON null.
  """
  @spec manifest_error(String.t() | nil, mode(), error_code()) :: t()
  def manifest_error(project_id, mode, code) do
    project_id = if Manifest.valid_project_id?(project_id), do: project_id
    report = %__MODULE__{project_id: project_id, mode: mode!(mode)}
    error = error_entry(nil, "manifest", code)
    %{report | ok: false, errors: [error], changes_may_have_occurred: uncertain?(mode, [code])}
  end

  @doc """
  Builds a refusal from the managed resource names for each account and their
  identified errors. Every other declared resource is blocked because apply
  cannot begin after a preflight failure. No changes have been committed.
  """
  @spec preflight_error(String.t(), mode(), %{String.t() => preflight_account()}, [failure(), ...]) ::
          t()
  def preflight_error(project_id, mode, accounts, failures)
      when is_non_struct_map(accounts) and is_list(failures) and failures != [] do
    by_resource =
      Enum.group_by(
        failures,
        fn
          {email, resource, _code} -> {email, resource}
          _invalid -> invalid!()
        end,
        &elem(&1, 2)
      )

    {results, remaining} = Enum.map_reduce(accounts, by_resource, &preflight_account/2)

    if map_size(remaining) != 0, do: invalid!()
    build(project_id, mode, Map.new(results))
  end

  def preflight_error(_project_id, _mode, _accounts, _failures), do: invalid!()

  defp preflight_account({email, %{resources: names, page_published: published}}, failures)
       when is_list(names) do
    {outcomes, remaining} =
      Enum.map_reduce(names, failures, fn name, remaining ->
        {codes, remaining} = Map.pop(remaining, {email, name})
        {{name, if(codes, do: {:failed, codes}, else: :blocked)}, remaining}
      end)

    {{email, %{resources: Map.new(outcomes), page_published: published}}, remaining}
  end

  defp preflight_account(_account, _failures), do: invalid!()

  @doc """
  Summarizes the final status of every managed resource.

  In check mode `{:deferred, :would_create | :would_update}` marks a change
  that requires provider verification. In apply mode `{:failed_after_commit,
  code}` represents a known write followed by a failure in the same resource.
  The `:outcome_unknown` code independently marks uncertainty.
  """
  @spec build(String.t(), mode(), %{String.t() => account_result()}) :: t()
  def build(project_id, mode, accounts)
      when is_non_struct_map(accounts) and map_size(accounts) > 0 do
    if !Manifest.valid_project_id?(project_id), do: invalid!()
    report = %__MODULE__{project_id: project_id, mode: mode!(mode)}
    report = Enum.reduce(accounts, report, &add_account/2)
    %{report | errors: Enum.sort_by(report.errors, &{&1.account, &1.resource, &1.code})}
  end

  def build(_project_id, _mode, _accounts), do: invalid!()

  @doc "Encodes a report as exactly one UTF-8 JSON object and one line feed."
  @spec encode(t()) :: binary()
  def encode(%{
        __struct__: __MODULE__,
        schema_version: 1,
        project_id: project,
        mode: mode,
        ok: ok,
        changed: changed,
        changes_may_have_occurred: uncertain,
        accounts: accounts,
        errors: errors
      })
      when is_non_struct_map(accounts) and is_list(errors) do
    if project != nil and !Manifest.valid_project_id?(project), do: invalid!()

    # A struct can be modified at runtime. Project each level onto the public
    # fields so even a mistakenly attached changeset or credential is excluded.
    json =
      Jason.encode!(%{
        schema_version: 1,
        project_id: project,
        mode: mode!(mode),
        ok: boolean!(ok),
        changed: boolean!(changed),
        changes_may_have_occurred: boolean!(uncertain),
        accounts: Map.new(accounts, &account_fields(&1, mode)),
        errors: Enum.map(errors, &error_fields/1)
      })

    json <> "\n"
  end

  def encode(_not_a_report), do: invalid!()

  defp account_fields(
         {email, %{booking: %{page_published: published}, resources: resources}},
         mode
       )
       when published in [nil, false, true] and is_non_struct_map(resources) do
    if !valid_email?(email), do: invalid!()
    entries = Map.new(resources, &resource_fields(&1, mode))
    {email, %{booking: %{page_published: published}, resources: entries}}
  end

  defp account_fields(_invalid, _mode), do: invalid!()

  defp resource_fields({name, %{status: status} = entry}, mode) do
    if !valid_resource?(name), do: invalid!()
    {name, status_fields(mode, status, Map.fetch(entry, :verification))}
  end

  defp resource_fields(_invalid, _mode), do: invalid!()

  defp status_fields(:check, status, {:ok, :deferred}) when status in @predictions,
    do: %{status: status, verification: :deferred}

  defp status_fields(_mode, status, :error) when status in [:unchanged, :failed, :blocked],
    do: %{status: status}

  defp status_fields(:check, status, :error) when status in @predictions, do: %{status: status}
  defp status_fields(:apply, status, :error) when status in @commits, do: %{status: status}
  defp status_fields(_mode, _status, _verification), do: invalid!()

  defp error_fields(%{account: nil, resource: "manifest", code: code}),
    do: error_entry(nil, "manifest", code)

  defp error_fields(%{account: email, resource: name, code: code}) do
    if !valid_email?(email) or !valid_resource?(name), do: invalid!()
    error_entry(email, name, code)
  end

  defp error_fields(_invalid), do: invalid!()

  defp add_account({email, %{page_published: published, resources: resources}}, report)
       when published in [nil, false, true] and is_non_struct_map(resources) and
              map_size(resources) > 0 do
    if !valid_email?(email), do: invalid!()

    {entries, report} =
      Enum.map_reduce(resources, report, fn {name, outcome}, acc ->
        add_resource(acc, email, name, outcome)
      end)

    account = %{resources: Map.new(entries), booking: %{page_published: published}}
    %{report | accounts: Map.put(report.accounts, email, account)}
  end

  defp add_account(_account, _report), do: invalid!()

  defp add_resource(report, email, name, outcome) do
    if !valid_resource?(name), do: invalid!()
    {entry, changed, codes} = resource_outcome(report.mode, outcome)
    errors = Enum.map(codes, &error_entry(email, name, &1))

    report = %{
      report
      | changed: report.changed or changed,
        ok: report.ok and codes == [],
        changes_may_have_occurred:
          report.changes_may_have_occurred or uncertain?(report.mode, codes),
        errors: errors ++ report.errors
    }

    {{name, entry}, report}
  end

  defp resource_outcome(_mode, :unchanged), do: {%{status: :unchanged}, false, []}
  defp resource_outcome(:apply, status) when status in @commits, do: {%{status: status}, true, []}

  defp resource_outcome(:check, status) when status in @predictions,
    do: {%{status: status}, true, []}

  defp resource_outcome(:check, {:deferred, status}) when status in @predictions,
    do: {%{status: status, verification: :deferred}, true, []}

  defp resource_outcome(_mode, :blocked), do: {%{status: :blocked}, false, [:dependency_failed]}

  defp resource_outcome(_mode, {:failed, codes}),
    do: {%{status: :failed}, false, failure_codes(codes)}

  defp resource_outcome(:apply, {:failed_after_commit, codes}),
    do: {%{status: :failed}, true, failure_codes(codes)}

  defp resource_outcome(_mode, _outcome), do: invalid!()

  defp failure_codes(code) when code in @errors, do: [code]
  defp failure_codes([_first | _rest] = codes) when is_list(codes), do: Enum.uniq(codes)
  defp failure_codes(_invalid), do: invalid!()

  defp error_entry(email, resource, code) when code in @errors,
    do: %{account: email, resource: resource, code: code}

  defp error_entry(_email, _resource, _code), do: invalid!()

  defp uncertain?(:check, codes) do
    if :outcome_unknown in codes, do: invalid!()
    false
  end

  defp uncertain?(:apply, codes), do: :outcome_unknown in codes

  defp valid_email?(email) when is_binary(email),
    do:
      String.valid?(email) and email == String.downcase(String.trim(email)) and
        EmailValidator.validate(email) == :ok

  defp valid_email?(_other), do: false

  defp valid_resource?(name)
       when name in ~w(account profile availability branding email_branding smtp),
       do: true

  defp valid_resource?("calendars." <> key), do: Manifest.valid_calendar_key?(key)
  defp valid_resource?(_name), do: false

  defp mode!(mode) when mode in [:check, :apply], do: mode
  defp mode!(_invalid), do: invalid!()

  defp boolean!(value) when is_boolean(value), do: value
  defp boolean!(_invalid), do: invalid!()

  @spec invalid!() :: no_return()
  defp invalid!, do: raise(ArgumentError, "invalid provisioning report")
end
