defmodule ControlKeelWeb.FindingComponents do
  use Phoenix.Component

  import ControlKeelWeb.CoreComponents, only: [icon: 1]

  @doc """
  Inline (non-modal) guided-fix detail for the session findings accordion.
  Tone tokens only; action buttons stay in the host page.
  """
  attr :finding, :map, required: true
  attr :fix, :map, required: true
  attr :copy_event, :string, default: nil

  def finding_fix_detail(assigns) do
    ~H"""
    <div class="space-y-4">
      <div class="flex items-center justify-between gap-4">
        <p class="text-xs font-semibold uppercase tracking-[0.14em] text-primary">
          Guided fix
        </p>
        <span class={[
          "inline-flex rounded-full px-2.5 py-1 text-xs font-semibold capitalize ring-1",
          @fix["supported"] && "bg-success/10 text-success ring-success/20",
          !@fix["supported"] && "bg-warning/10 text-warning ring-warning/20"
        ]}>
          {if @fix["supported"], do: "supported", else: "manual review"}
        </span>
      </div>

      <p class="text-sm leading-relaxed text-muted-foreground">{@fix["summary"]}</p>

      <div class="grid grid-cols-2 justify-between gap-6 max-[900px]:grid-cols-1">
        <div>
          <p class="text-sm font-semibold text-foreground">Why</p>
          <p class="mt-1 text-sm text-muted-foreground">{@fix["why"]}</p>
        </div>
        <div>
          <p class="text-sm font-semibold text-foreground">Requires human</p>
          <p class="mt-1 text-sm text-muted-foreground">
            {if @fix["requires_human"], do: "Yes", else: "No"}
          </p>
        </div>
      </div>

      <div :if={@fix["steps"] != [] && @fix["steps"]}>
        <p class="text-sm font-semibold text-foreground">Steps</p>
        <ol class="mt-2 list-decimal space-y-1.5 pl-5 text-sm text-muted-foreground">
          <%= for step <- @fix["steps"] || [] do %>
            <li class="leading-relaxed">{step}</li>
          <% end %>
        </ol>
      </div>

      <div :if={@fix["example"]}>
        <p class="text-sm font-semibold text-foreground">Example</p>
        <pre class="mt-2 m-0 p-2 border rounded-xl bg-muted/[0.03] text-muted-foreground whitespace-pre-wrap break-words font-mono text-xs leading-[1.6]"><code>{@fix["example"]}</code></pre>
      </div>

      <div :if={@fix["agent_prompt"]}>
        <div class="flex items-center justify-between gap-2">
          <p class="text-sm font-semibold text-foreground">Agent prompt</p>
          <button
            :if={@copy_event}
            type="button"
            phx-click={@copy_event}
            phx-value-id={@finding.id}
            title="Copy fix prompt"
            aria-label="Copy fix prompt"
            class="rounded-md p-1 text-muted-foreground transition hover:text-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary/50 cursor-pointer"
          >
            <.icon name="hero-clipboard" class="size-4" />
          </button>
        </div>
        <pre class="mt-2 m-0 p-2 border rounded-xl bg-muted/[0.03] text-muted-foreground whitespace-pre-wrap break-words font-mono text-xs leading-[1.6]"><code>{@fix["agent_prompt"]}</code></pre>
      </div>
    </div>
    """
  end
end
