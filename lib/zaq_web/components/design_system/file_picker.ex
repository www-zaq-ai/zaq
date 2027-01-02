defmodule ZaqWeb.Components.DesignSystem.FilePicker do
  @moduledoc """
  A compact single-file picker and form layout. The calling LiveView owns
  upload validation, the submit and removal events, and the selected file.
  """

  use Phoenix.Component
  use Gettext, backend: ZaqWeb.Gettext

  import ZaqWeb.Components.DesignSystem.Button, only: [button: 1]
  import ZaqWeb.CoreComponents, only: [icon: 1]

  attr :id, :string, required: true

  attr :upload, :any,
    required: true,
    doc: "LiveView upload configuration, or nil for an inert picker."

  attr :label, :string, required: true
  attr :prompt, :string, required: true
  attr :accept, :string, default: nil
  attr :disabled, :boolean, default: false
  attr :describedby, :string, default: nil

  def file_picker(assigns) do
    assigns =
      assign(assigns,
        entry: assigns.upload && List.first(assigns.upload.entries),
        input_id: if(assigns.upload, do: assigns.upload.ref, else: "#{assigns.id}-input")
      )

    ~H"""
    <label
      id={@id}
      for={@input_id}
      class="relative flex min-w-0 flex-1 basis-52 items-center gap-2 rounded-lg border border-dashed px-4 py-2.5 text-left focus-within:ring-2 focus-within:ring-[var(--zaq-border-color-accent)]"
      style="border-color: var(--zaq-border-color-default); color: var(--zaq-text-color-body-secondary);"
    >
      <span class="shrink-0" aria-hidden="true">
        <.icon name="hero-arrow-up-tray" class="zaq-icon-sm" />
      </span>
      <span class="zaq-text-caption min-w-0 break-all font-mono" aria-hidden="true">
        {if @entry, do: @entry.client_name, else: @prompt}
      </span>
      <.live_file_input
        :if={@upload}
        upload={@upload}
        accept={@accept || (@upload.accept != :any && @upload.accept)}
        disabled={@disabled}
        class="absolute inset-0 size-full cursor-pointer opacity-0 disabled:cursor-not-allowed"
        aria-label={@label}
        aria-describedby={@describedby}
      />
      <input
        :if={!@upload}
        id={@input_id}
        type="file"
        disabled
        accept={@accept}
        class="absolute inset-0 size-full cursor-not-allowed opacity-0"
        aria-label={@label}
        aria-describedby={@describedby}
      />
    </label>
    """
  end

  attr :id, :string, required: true
  attr :form_id, :string, required: true
  attr :heading, :string, default: nil
  attr :rest, :global
  slot :inner_block, required: true
  slot :feedback

  def inline_file_form(assigns) do
    ~H"""
    <div id={@id} class="space-y-3">
      <h3
        :if={@heading}
        class="zaq-text-caption font-mono uppercase tracking-wider"
        style="color: var(--zaq-text-color-body-tertiary);"
      >
        {@heading}
      </h3>
      <form
        id={@form_id}
        class="mx-auto flex max-w-md flex-wrap items-center justify-center gap-3"
        {@rest}
      >
        {render_slot(@inner_block)}
      </form>
      {render_slot(@feedback)}
    </div>
    """
  end

  attr :hint_id, :string, required: true
  attr :hint, :string, default: nil
  attr :errors, :list, default: []
  attr :entry_errors, :list, default: []
  attr :on_remove, :any, default: nil
  attr :disabled, :boolean, default: false

  def file_feedback(assigns) do
    ~H"""
    <p :if={@hint} id={@hint_id} class="zaq-text-caption">{@hint}</p>
    <p :for={error <- @errors} class="zaq-field-error" role="alert">{error}</p>
    <div
      :if={@on_remove || @entry_errors != []}
      class="flex flex-wrap items-center justify-center gap-2"
    >
      <.button :if={@on_remove} variant={:ghost} phx-click={@on_remove} disabled={@disabled}>
        {gettext("Remove file")}
      </.button>
      <p :for={error <- @entry_errors} class="zaq-field-error" role="alert">{error}</p>
    </div>
    """
  end
end
