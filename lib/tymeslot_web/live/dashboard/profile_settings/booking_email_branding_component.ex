defmodule TymeslotWeb.Dashboard.ProfileSettings.BookingEmailBrandingComponent do
  @moduledoc """
  Edits the current organizer's booking email overrides and renders a local
  confirmation preview. New logos and individual resets are drafts until saved.
  """

  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  import TymeslotWeb.Dashboard.ThemeSettings.ThemeCustomization.Pickers.ColourPickerWidget,
    only: [colour_picker_widget: 1]

  alias Ecto.Changeset
  alias Tymeslot.Emails.{BookingBranding, BookingBrandingPreview}
  alias Tymeslot.Utils.Colour
  alias TymeslotWeb.Helpers.{FormErrors, ImageUploadErrors, UploadHandler}
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  @text_fields ~w(name accent_color)

  @impl Phoenix.LiveComponent
  def update(%{current_user: %{id: user_id}} = assigns, socket) do
    socket =
      if socket.assigns[:owner_id] == user_id do
        assign(socket, assigns)
      else
        socket
        |> assign(assigns)
        |> assign(:owner_id, user_id)
        |> load_brand()
        |> allow_upload(:booking_brand_logo,
          accept: BookingBranding.logo_extensions(),
          auto_upload: true,
          max_entries: 1,
          max_file_size: BookingBranding.logo_max_bytes(),
          progress: &upload_progress/3
        )
      end

    {:ok, socket}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change_brand", %{"brand" => params}, socket) do
    {:noreply, change_text(socket, params)}
  end

  def handle_event("choose_accent", %{"choice" => value}, socket) do
    case Colour.cast_hex(value) do
      {:ok, hex} -> {:noreply, change_text(socket, %{"accent_color" => hex})}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("reset_brand_field", %{"field" => "logo_bytes"}, socket) do
    {:noreply, socket |> clear_feedback() |> assign(logo: :inherit, upload_error: nil)}
  end

  def handle_event("reset_brand_field", %{"field" => field}, socket) when field in @text_fields do
    {:noreply, change_text(socket, %{field => ""})}
  end

  def handle_event("validate_brand_logo", _params, socket) do
    upload = socket.assigns.uploads.booking_brand_logo
    errors = upload_errors(upload) ++ Enum.flat_map(upload.entries, &upload_errors(upload, &1))
    {socket, _status} = UploadHandler.settle_upload(socket, :booking_brand_logo)

    {:noreply, assign(socket, :upload_error, upload_error(List.first(errors)))}
  end

  def handle_event("submit_brand", %{"brand" => params} = payload, socket) when is_map(params) do
    if Enum.all?(Map.take(params, @text_fields), fn {_field, value} -> valid_input?(value) end) do
      socket = change_text(socket, params)
      {:noreply, submit(socket, Map.get(payload, "action", "save"))}
    else
      {:noreply, assign(socket, :status, :invalid_input)}
    end
  end

  def handle_event("reload_brand", _params, socket) do
    {:noreply, load_brand(socket)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp load_brand(socket) do
    brand = BookingBranding.get(socket.assigns.owner_id)

    assign(socket,
      brand: brand,
      defaults: BookingBrandingPreview.defaults(socket.assigns.current_user),
      params: %{"name" => brand && brand.name, "accent_color" => brand && brand.accent_color},
      logo: :unchanged,
      errors: %{},
      upload_error: nil,
      status: nil,
      preview: nil
    )
  end

  defp change_text(socket, params) when is_map(params) do
    # Keep only the form's known fields and bound retained draft data even
    # when an event bypasses the inputs' maxlength attributes.
    accepted =
      for field <- @text_fields,
          value = Map.get(params, field),
          valid_input?(value),
          into: %{},
          do: {field, value}

    socket
    |> clear_feedback()
    |> assign(:params, Map.merge(socket.assigns.params, accepted))
  end

  defp change_text(socket, _params), do: socket

  defp valid_input?(value),
    do: is_binary(value) and byte_size(value) <= 512 and String.valid?(value)

  defp clear_feedback(socket), do: assign(socket, errors: %{}, status: nil, preview: nil)

  defp upload_progress(_upload, %{done?: true}, socket) do
    case UploadHandler.settle_upload(socket, :booking_brand_logo) do
      {socket, :settled} -> {:noreply, consume_logo(socket)}
      {socket, :in_progress} -> {:noreply, socket}
    end
  end

  defp upload_progress(_upload, _entry, socket), do: {:noreply, socket}

  defp consume_logo(socket) do
    results =
      consume_uploaded_entries(socket, :booking_brand_logo, fn %{path: path}, _entry ->
        result =
          with {:ok, original} <- File.read(path),
               {:ok, png} <- BookingBranding.prepare_logo(original) do
            {:ok, original, png}
          end

        {:ok, result}
      end)

    case results do
      [{:ok, original, png}] ->
        socket |> clear_feedback() |> assign(logo: {:upload, original, png}, upload_error: nil)

      [{:error, reason}] ->
        assign(socket, :upload_error, upload_error(reason))

      [] ->
        socket
    end
  end

  defp upload_error(nil), do: nil
  defp upload_error(:busy), do: ImageUploadErrors.busy_message()
  defp upload_error(:too_many_files), do: dgettext("dashboard_profile", "Choose one image.")

  defp upload_error(:too_large),
    do: dgettext("dashboard_profile", "The logo must be 1 MB or smaller.")

  defp upload_error(_reason),
    do: dgettext("dashboard_profile", "Choose a readable PNG, JPEG or WebP image.")

  defp submit(socket, action) when action in ["save", "preview"] do
    if upload_pending?(socket) do
      assign(socket, :status, :upload_pending)
    else
      changeset =
        BookingBranding.changeset(socket.assigns.brand, text_attrs(socket.assigns.params))

      if changeset.valid? do
        submit_valid(socket, changeset, action)
      else
        assign(socket, :errors, FormErrors.to_map(changeset))
      end
    end
  end

  defp submit(socket, _action), do: socket

  defp text_attrs(params) do
    %{name: params["name"], accent_color: params["accent_color"]}
  end

  defp upload_pending?(socket),
    do: Enum.any?(UploadHandler.upload_entries(socket, :booking_brand_logo), &(!&1.done?))

  defp submit_valid(socket, changeset, "preview") do
    draft =
      changeset
      |> Changeset.apply_changes()
      |> Map.take([:name, :accent_color])
      |> Map.put(:logo_bytes, draft_logo(socket.assigns.brand, socket.assigns.logo))

    case BookingBrandingPreview.render(socket.assigns.current_user, draft) do
      {:ok, html} -> assign(socket, preview: html, status: nil)
      {:error, _reason} -> assign(socket, :status, :preview_failed)
    end
  end

  defp submit_valid(socket, changeset, "save") do
    attrs = Map.merge(changeset.changes, logo_change(socket.assigns.logo))

    case BookingBranding.update(socket.assigns.owner_id, attrs, expected: socket.assigns.brand) do
      {:ok, brand} ->
        assign(socket,
          brand: brand,
          params: %{"name" => brand.name, "accent_color" => brand.accent_color},
          logo: :unchanged,
          upload_error: nil,
          status: :saved
        )

      {:error, %Changeset{} = errors} ->
        assign(socket, :errors, FormErrors.to_map(errors))

      {:error, :concurrent_change} ->
        assign(socket, :status, :concurrent_change)

      {:error, :busy} ->
        assign(socket, :upload_error, upload_error(:busy))

      {:error, _reason} ->
        assign(socket, :status, :save_failed)
    end
  end

  defp logo_change(:unchanged), do: %{}
  defp logo_change(:inherit), do: %{logo_bytes: nil}
  defp logo_change({:upload, original, _png}), do: %{logo_bytes: original}

  defp draft_logo(brand, :unchanged), do: brand && brand.logo_bytes
  defp draft_logo(_brand, :inherit), do: nil
  defp draft_logo(_brand, {:upload, _original, png}), do: png

  defp data_url(nil), do: nil
  defp data_url(png), do: "data:image/png;base64," <> Base.encode64(png)

  defp status_message(:saved), do: dgettext("dashboard_profile", "Booking email branding saved.")

  defp status_message(:upload_pending),
    do: dgettext("dashboard_profile", "Wait for the logo upload to finish.")

  defp status_message(:preview_failed),
    do: dgettext("dashboard_profile", "The confirmation preview is unavailable. Try again.")

  defp status_message(:concurrent_change),
    do:
      dgettext(
        "dashboard_profile",
        "These settings changed in another session. Reload them before saving."
      )

  defp status_message(:save_failed),
    do: dgettext("dashboard_profile", "Booking email branding could not be saved. Try again.")

  defp status_message(:invalid_input),
    do: dgettext("dashboard_profile", "Enter a valid name and accent colour.")

  @impl Phoenix.LiveComponent
  def render(assigns) do
    logo = draft_logo(assigns.brand, assigns.logo)

    picker_colour =
      case Colour.cast_hex(assigns.params["accent_color"]) do
        {:ok, hex} -> hex
        :error -> assigns.defaults.accent_color
      end

    assigns =
      assign(assigns,
        picker_colour: picker_colour,
        logo_override?: is_binary(logo),
        logo_url: data_url(logo || assigns.defaults.logo_bytes),
        upload_pending?: Enum.any?(assigns.uploads.booking_brand_logo.entries, &(!&1.done?))
      )

    ~H"""
    <div id={@id}>
      <.card>
        <.subsection_header
          level={2}
          size={:lg}
          icon="hero-envelope"
          title={dgettext("dashboard_profile", "Booking email branding")}
        />
        <p class="mt-2 text-token-sm text-tymeslot-600">
          {dgettext(
            "dashboard_profile",
            "Customize booking confirmations, reminders, cancellations and rescheduling emails."
          )}
        </p>

        <.form
          for={%{}}
          id="booking-brand-logo-form"
          phx-change="validate_brand_logo"
          phx-target={@myself}
          class="mt-6 space-y-3"
          novalidate
        >
          <label
            for={@uploads.booking_brand_logo.ref}
            class="block text-token-sm font-semibold text-tymeslot-800"
          >
            {dgettext("dashboard_profile", "Logo")}
          </label>
          <div class="flex flex-wrap items-center gap-3">
            <img
              :if={@logo_url}
              src={@logo_url}
              alt={dgettext("dashboard_profile", "Booking email logo")}
              class="h-10 w-auto max-w-[150px] object-contain"
            />
            <.live_file_input
              upload={@uploads.booking_brand_logo}
              class="max-w-full text-token-sm"
              aria-describedby="booking-brand-logo-feedback"
            />
            <.action_button
              :if={@logo_override?}
              variant={:ghost}
              size={:sm}
              phx-click="reset_brand_field"
              phx-value-field="logo_bytes"
              phx-target={@myself}
              disabled={@upload_pending?}
            >
              {dgettext("dashboard_profile", "Use default logo")}
            </.action_button>
          </div>
          <div id="booking-brand-logo-feedback" aria-live="polite">
            <p :if={!@logo_override?} class="text-token-sm text-tymeslot-600">
              {dgettext("dashboard_profile", "Using the platform logo.")}
            </p>
            <p :if={@upload_error} class="form-error" role="alert">{@upload_error}</p>
            <p :if={@upload_pending?} class="text-token-sm text-tymeslot-600">
              {dgettext("dashboard_profile", "Uploading logo…")}
            </p>
          </div>
        </.form>

        <.form_wrapper
          for={%{}}
          id="booking-brand-form"
          phx-change="change_brand"
          phx-submit="submit_brand"
          phx-target={@myself}
          class="mt-6 space-y-5"
          novalidate
        >
          <div class="flex flex-wrap items-end gap-3">
            <.input
              id="booking-brand-name"
              name="brand[name]"
              value={@params["name"]}
              placeholder={@defaults.name}
              label={dgettext("dashboard_profile", "Email display name")}
              maxlength={60}
              errors={FormValidationHelpers.field_errors(@errors, :name)}
            />
            <.action_button
              :if={@params["name"] not in [nil, ""]}
              variant={:ghost}
              size={:sm}
              phx-click="reset_brand_field"
              phx-value-field="name"
              phx-target={@myself}
            >
              {dgettext("dashboard_profile", "Use default name")}
            </.action_button>
          </div>
          <div class="flex flex-wrap items-end gap-3">
            <.input
              id="booking-brand-accent"
              name="brand[accent_color]"
              value={@params["accent_color"]}
              placeholder={@defaults.accent_color}
              label={dgettext("dashboard_profile", "Accent colour")}
              maxlength={7}
              spellcheck="false"
              autocomplete="off"
              errors={FormValidationHelpers.field_errors(@errors, :accent_color)}
            />
            <.action_button
              :if={@params["accent_color"] not in [nil, ""]}
              variant={:ghost}
              size={:sm}
              phx-click="reset_brand_field"
              phx-value-field="accent_color"
              phx-target={@myself}
            >
              {dgettext("dashboard_profile", "Use default colour")}
            </.action_button>
          </div>
          <details class="space-y-3">
            <summary class="cursor-pointer text-token-sm font-semibold text-tymeslot-800">
              {dgettext("dashboard_profile", "Pick a colour")}
            </summary>
            <.colour_picker_widget
              id="booking-brand-colour-picker"
              initial_hex={@picker_colour}
              commit_event="choose_accent"
              target={@myself}
            />
          </details>

          <div class="flex flex-wrap gap-3">
            <.action_button type="submit" name="action" value="save" disabled={@upload_pending?}>
              {dgettext("dashboard_profile", "Save branding")}
            </.action_button>
            <.action_button
              type="submit"
              name="action"
              value="preview"
              variant={:secondary}
              disabled={@upload_pending?}
            >
              {dgettext("dashboard_profile", "Preview confirmation")}
            </.action_button>
          </div>
        </.form_wrapper>

        <p
          :if={@status}
          id="booking-brand-status"
          class={[
            "mt-4 text-token-sm",
            if(@status == :saved, do: "text-green-700", else: "form-error")
          ]}
          role={if @status == :saved, do: "status", else: "alert"}
        >
          {status_message(@status)}
        </p>
        <.action_button
          :if={@status == :concurrent_change}
          variant={:secondary}
          size={:sm}
          phx-click="reload_brand"
          phx-target={@myself}
          class="mt-2"
        >
          {dgettext("dashboard_profile", "Reload branding")}
        </.action_button>
        <iframe
          :if={@preview}
          id="booking-brand-preview"
          title={dgettext("dashboard_profile", "Booking confirmation preview")}
          sandbox=""
          srcdoc={@preview}
          class="mt-6 h-[38rem] w-full rounded-token-xl border border-tymeslot-200"
        ></iframe>
      </.card>
    </div>
    """
  end
end
