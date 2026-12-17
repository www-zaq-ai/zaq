defmodule ZaqWeb.Live.BO.System.SystemConfig.TelemetryTab do
  @moduledoc """
  Tab component for the BO system configuration page.
  """
  use ZaqWeb, :html

  # ── Telemetry Panel ────────────────────────────────────────────────────

  attr :form, :any, required: true
  attr :studio_running, :boolean, default: false
  attr :studio_can_start, :boolean, default: false

  def panel(assigns) do
    ~H"""
    <div id="jido-studio-settings" class="zaq-card mb-6" style="padding: var(--zaq-scale-24);">
      <div class="flex flex-wrap items-center gap-4">
        <ZaqWeb.Components.DesignSystem.Switch.switch
          id="jido-studio-toggle"
          label="Jido Studio"
          description="Enable Studio on this BO node for monitoring and debugging. Off after every restart."
          layout={:setting_row}
          checked={@studio_running}
          disabled={@studio_running || !@studio_can_start}
          phx-click="start_jido_studio"
          class="min-w-0 flex-1"
        />
        <ZaqWeb.Components.DesignSystem.Button.button
          :if={@studio_running && @studio_can_start}
          id="open-jido-studio"
          href={~p"/bo/studio"}
          target="_blank"
          rel="noopener noreferrer"
          variant={:secondary}
          icon="hero-arrow-top-right-on-square"
        >
          Open Studio
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>
      <p
        :if={@studio_running}
        class="zaq-text-caption mt-3"
        style="color: var(--zaq-text-color-body-secondary);"
      >
        Restart ZAQ to turn off. Runtime shutdown is not supported yet.
      </p>
      <p
        :if={!@studio_can_start}
        class="zaq-text-caption mt-3"
        style="color: var(--zaq-text-color-body-secondary);"
      >
        Only administrators can enable and access Jido Studio.
      </p>
    </div>
    <div
      class="rounded-2xl border shadow-sm overflow-hidden"
      style="background-color: var(--zaq-surface-color-raised); border-color: var(--zaq-border-color-default);"
    >
      <div
        class="px-8 py-5 border-b"
        style="border-color: var(--zaq-border-color-default); background-color: var(--zaq-surface-color-base);"
      >
        <h2
          class="font-mono text-[0.95rem] font-bold"
          style="color: var(--zaq-text-color-body-default);"
        >
          Telemetry Collection
        </h2>
        <p class="font-mono text-[0.75rem] mt-0.5" style="color: var(--zaq-text-color-body-tertiary);">
          Control infra event capture and minimum duration thresholds.
        </p>
      </div>
      <div class="px-8 py-6">
        <.form
          id="telemetry-config-form"
          for={@form}
          phx-submit="save_telemetry"
          phx-change="validate_telemetry"
          class="space-y-5"
        >
          <ZaqWeb.Components.DesignSystem.Switch.switch
            name="telemetry_config[capture_infra_metrics]"
            checked={@form[:capture_infra_metrics].value in [true, "true"]}
            label="Capture infra metrics"
            description="Collect Phoenix request, Repo query, and Oban runtime metrics."
            layout={:setting_row}
          />
          <div class="grid grid-cols-2 gap-4">
            <div>
              <label
                class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
                style="color: var(--zaq-text-color-body-secondary);"
              >
                Request Duration Threshold (ms)
              </label>
              <input
                type="number"
                min="0"
                name="telemetry_config[request_duration_threshold_ms]"
                value={@form[:request_duration_threshold_ms].value}
                phx-debounce="400"
                placeholder="0"
                class="w-full zaq-control-text"
              />
              <p
                :for={{msg, opts} <- @form[:request_duration_threshold_ms].errors}
                class="font-mono text-[0.72rem] mt-1.5"
                style="color: var(--zaq-text-color-body-danger);"
              >
                {translate_error({msg, opts})}
              </p>
            </div>
            <div>
              <label
                class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
                style="color: var(--zaq-text-color-body-secondary);"
              >
                Repo Query Threshold (ms)
              </label>
              <input
                type="number"
                min="0"
                name="telemetry_config[repo_query_duration_threshold_ms]"
                value={@form[:repo_query_duration_threshold_ms].value}
                phx-debounce="400"
                placeholder="0"
                class="w-full zaq-control-text"
              />
              <p
                :for={{msg, opts} <- @form[:repo_query_duration_threshold_ms].errors}
                class="font-mono text-[0.72rem] mt-1.5"
                style="color: var(--zaq-text-color-body-danger);"
              >
                {translate_error({msg, opts})}
              </p>
            </div>
            <div>
              <label
                class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
                style="color: var(--zaq-text-color-body-secondary);"
              >
                No-Answer Alert Threshold (%)
              </label>
              <input
                type="number"
                min="0"
                max="100"
                name="telemetry_config[no_answer_alert_threshold_percent]"
                value={@form[:no_answer_alert_threshold_percent].value}
                phx-debounce="400"
                placeholder="10"
                class="w-full zaq-control-text"
              />
              <p
                :for={{msg, opts} <- @form[:no_answer_alert_threshold_percent].errors}
                class="font-mono text-[0.72rem] mt-1.5"
                style="color: var(--zaq-text-color-body-danger);"
              >
                {translate_error({msg, opts})}
              </p>
            </div>
            <div>
              <label
                class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
                style="color: var(--zaq-text-color-body-secondary);"
              >
                Conversations Response SLA (ms)
              </label>
              <input
                type="number"
                min="0"
                name="telemetry_config[conversation_response_sla_ms]"
                value={@form[:conversation_response_sla_ms].value}
                phx-debounce="400"
                placeholder="1500"
                class="w-full zaq-control-text"
              />
              <p
                :for={{msg, opts} <- @form[:conversation_response_sla_ms].errors}
                class="font-mono text-[0.72rem] mt-1.5"
                style="color: var(--zaq-text-color-body-danger);"
              >
                {translate_error({msg, opts})}
              </p>
            </div>
          </div>
          <div
            class="rounded-xl border px-4 py-3"
            style="background-color: var(--zaq-surface-color-base); border-color: var(--zaq-border-color-default);"
          >
            <p
              class="font-mono text-[0.72rem] leading-relaxed"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Thresholds are applied by the telemetry collector and Conversations dashboard alerts.
              Use
              <span class="font-semibold" style="color: var(--zaq-text-color-body-secondary);">0</span>
              to capture every event.
            </p>
          </div>
          <div class="pt-2">
            <ZaqWeb.Components.DesignSystem.Button.button
              type="submit"
              variant={:primary}
              class="zaq-focus-visible"
            >
              Save Telemetry Settings
            </ZaqWeb.Components.DesignSystem.Button.button>
          </div>
        </.form>
      </div>
    </div>
    """
  end
end
