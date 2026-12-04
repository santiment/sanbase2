defmodule SanbaseWeb.MetricsAccessComponents do
  @moduledoc """
  Building blocks of the public metrics-by-plan page (`SanbaseWeb.MetricsAccessLive`):
  the toolbar controls, the stat cards, the two-segment access bar and the cells
  and rows of the plan and compare tables.

  The access bar has two equal halves, history on the left and delay on the
  right. Each half shows a state, never an amount: green when unlimited, amber
  (history) or red (delay) when limited, empty with a lock when locked.
  """
  use SanbaseWeb, :html

  alias Sanbase.Billing.Plan.PlanMetricAccess
  alias SanbaseWeb.MetricsAccessFormat

  # Limited history is amber, a delay is red. The theme's `warning` is an
  # orange-red next to `error`, so amber comes from the Tailwind palette. The
  # text under a bar is never coloured: the bar carries the state.
  @amber_fill "bg-amber-500"

  # Category hues, assigned by taxonomy position. Kept apart from the access
  # bar's green / amber / red. The breadcrumb's left edge and the arrow into the
  # group take the hue at full strength.
  @hues [
    %{
      key: "indigo",
      edge: "border-l-indigo-500",
      arrow: "text-indigo-500",
      tint: "bg-indigo-500/15"
    },
    %{key: "teal", edge: "border-l-teal-500", arrow: "text-teal-500", tint: "bg-teal-500/15"},
    %{
      key: "fuchsia",
      edge: "border-l-fuchsia-500",
      arrow: "text-fuchsia-500",
      tint: "bg-fuchsia-500/15"
    },
    %{key: "sky", edge: "border-l-sky-500", arrow: "text-sky-500", tint: "bg-sky-500/15"},
    %{
      key: "violet",
      edge: "border-l-violet-500",
      arrow: "text-violet-500",
      tint: "bg-violet-500/15"
    },
    %{key: "cyan", edge: "border-l-cyan-500", arrow: "text-cyan-500", tint: "bg-cyan-500/15"},
    %{key: "blue", edge: "border-l-blue-500", arrow: "text-blue-500", tint: "bg-blue-500/15"},
    %{
      key: "purple",
      edge: "border-l-purple-500",
      arrow: "text-purple-500",
      tint: "bg-purple-500/15"
    }
  ]
  @other_hue %{
    key: "other",
    edge: "border-l-base-content/25",
    arrow: "text-base-content/40",
    tint: "bg-base-content/10"
  }

  @doc """
  Category name => hue key, by position among the categories of `rows` (already
  in taxonomy order). "Other" has no hue.
  """
  @spec category_hues([map()]) :: %{String.t() => String.t()}
  def category_hues(rows) do
    rows
    |> Enum.map(& &1.category)
    |> Enum.uniq()
    |> Enum.reject(&(&1 == "Other"))
    |> Enum.with_index()
    |> Map.new(fn {category, index} ->
      {category, Enum.at(@hues, rem(index, length(@hues))).key}
    end)
  end

  ## Toolbar

  @doc """
  The bar that sticks to the top of the viewport: one control picking a plan
  (the plan view), Compare all plans (the compare view) or Compare two plans
  (the diff view), and the channel control. The plan view shows both channels,
  so there the channel control only says so; in the compare and diff views it is
  a row of two cards, one per channel, the selected one in the channel's colour,
  so it cannot be missed. The diff view adds a
  second line: the two plans it compares, and a swap.
  """
  attr :plans, :list, required: true
  attr :view, :atom, required: true
  attr :selected, :string, required: true, doc: "the plan of the plan view"
  attr :channel, :atom, required: true
  attr :plan_path, :any, required: true, doc: "plan key => URL"
  attr :compare_path, :string, required: true
  attr :diff_path, :string, required: true
  attr :channel_path, :any, required: true, doc: "channel => URL"
  attr :pair_form, :any, default: nil, doc: "the diff view's From / To form"
  attr :swap_path, :string, default: nil, doc: "the diff view with its plans swapped"
  attr :plan_form, :any, required: true, doc: "the plan view's plan (the phone select)"

  def plan_bar(assigns) do
    ~H"""
    <div
      id="plan-bar"
      phx-hook="PlanBarHeight"
      class="-mx-1 scroll-mt-4 px-1 pt-3 pb-2"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-6 gap-y-3 rounded-xl border border-base-300 bg-base-100 px-4 py-3 shadow-sm">
        <%!-- Phones: the view as a three-way switch, and the plan as a select. --%>
        <div id="mobile-picker" class="grid w-full gap-2 md:hidden">
          <nav
            id="mobile-view-picker"
            aria-label="View"
            class="grid grid-cols-3 gap-0.5 rounded-lg border border-base-300 bg-base-200 p-0.5"
          >
            <.link
              :for={
                {id, label, view, path} <- [
                  {"mobile-view-plan", "One plan", :plan, @plan_path.(@selected)},
                  {"mobile-view-compare", "All plans", :compare, @compare_path},
                  {"mobile-view-diff", "Two plans", :diff, @diff_path}
                ]
              }
              id={id}
              patch={path}
              aria-current={@view == view && "true"}
              class={[plan_option_class(@view == view), "justify-center"]}
            >
              {label}
            </.link>
          </nav>
          <.form :if={@view == :plan} for={@plan_form} id="mobile-plan-form" phx-change="plan">
            <.prefixed_select
              id="mobile-plan"
              name={@plan_form[:plan].name}
              prefix="Plan"
              pad="pl-12"
            >
              <option
                :for={plan <- @plans}
                value={plan.key}
                selected={plan.key == @plan_form[:plan].value}
              >
                {plan.label}
              </option>
            </.prefixed_select>
          </.form>
        </div>

        <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-2 max-md:hidden">
          <span id="plan-label" class="text-sm font-semibold">Plan</span>
          <nav
            id="plan-picker"
            aria-labelledby="plan-label"
            class={
              [
                "flex flex-wrap items-stretch gap-0.5 rounded-lg border border-base-300 bg-base-200 p-0.5",
                # Below md: one row that scrolls sideways, without a scrollbar.
                "max-md:min-w-0 max-md:flex-nowrap max-md:overflow-x-auto",
                "max-md:[scrollbar-width:none] max-md:[&::-webkit-scrollbar]:hidden"
              ]
            }
          >
            <.link
              :for={plan <- @plans}
              id={"plan-#{plan.key}"}
              patch={@plan_path.(plan.key)}
              aria-current={(@view == :plan and plan.key == @selected) && "true"}
              title={includes(plan.includes)}
              class={plan_option_class(@view == :plan and plan.key == @selected)}
            >
              {plan.label}
            </.link>
            <span aria-hidden="true" class="mx-0.5 my-1.5 hidden w-px shrink-0 bg-base-300 xl:block" />
            <.link
              id="view-compare"
              patch={@compare_path}
              aria-current={@view == :compare && "true"}
              class={plan_option_class(@view == :compare)}
            >
              <.icon name="hero-squares-2x2-mini" class="mr-1.5 size-4" /> Compare all plans
            </.link>
            <.link
              id="view-diff"
              patch={@diff_path}
              aria-current={@view == :diff && "true"}
              class={plan_option_class(@view == :diff)}
            >
              <.icon name="hero-arrows-right-left-mini" class="mr-1.5 size-4" /> Compare two plans
            </.link>
          </nav>
        </div>

        <%!-- The plan view's channel line is informational: hidden below md. --%>
        <div :if={@view == :plan} class="flex flex-wrap items-center gap-x-3 gap-y-2 max-md:hidden">
          <span id="channel-label" class="text-sm text-base-content/70">Showing access in</span>
          <div
            id="channel-switch"
            data-mode="both"
            title="This view shows both"
            class="flex h-10 cursor-default items-stretch gap-1 rounded-lg border border-base-300 bg-base-200 p-0.5"
          >
            <span
              :for={option <- channel_options()}
              id={"channel-#{option.key}"}
              class="inline-flex items-center gap-1.5 whitespace-nowrap rounded-md bg-base-100 px-3 text-sm font-medium text-base-content/80 shadow-sm"
            >
              <.icon name="hero-check-mini" class="size-4 text-success" />
              {option.label}
            </span>
            <span class="sr-only">This view shows both channels</span>
          </div>
        </div>

        <%!-- The compare views show one channel: two cards, each saying what the
             channel is, the selected one in the channel's colour. --%>
        <nav
          :if={@view in [:compare, :diff]}
          id="channel-switch"
          data-mode="toggle"
          aria-labelledby="channel-label"
          aria-describedby="channel-note"
          class="grid w-full grid-cols-2 gap-2 border-t border-base-300 pt-3 md:gap-3"
        >
          <span id="channel-label" class="sr-only">Showing access via</span>
          <p
            id="channel-note"
            class="col-span-2 flex items-start gap-1.5 text-sm leading-5 text-base-content/80"
          >
            <.icon
              name="hero-information-circle-mini"
              class="mt-0.5 size-4 shrink-0 text-base-content/50"
            />
            <span>
              <span class="font-semibold text-base-content">Where will you use the data?</span>
              <span class="max-sm:hidden">
                Plans give different access in the Sanbase web app and through the API. Pick the one you will get your data from.
              </span>
              <span class="sm:hidden">Plans give different access in each.</span>
            </span>
          </p>
          <.link
            :for={option <- channel_options()}
            id={"channel-#{option.key}"}
            patch={@channel_path.(option.key)}
            aria-current={@channel == option.key && "true"}
            class={[
              "flex min-w-0 cursor-pointer items-center gap-3 rounded-xl border-[1.5px] px-3 py-2 outline-none max-sm:gap-2 max-sm:px-2.5",
              "transition-colors duration-150 focus-visible:ring-2 focus-visible:ring-offset-1",
              option.ring,
              if(@channel == option.key,
                do: option.card,
                else: "border-base-300 hover:border-base-content/30 hover:bg-base-200/50"
              )
            ]}
          >
            <span class={[
              "grid size-9 shrink-0 place-items-center rounded-lg transition-colors duration-150 max-sm:size-7",
              if(@channel == option.key,
                do: [option.fill, "text-white"],
                else: "bg-base-200 text-base-content/60"
              )
            ]}>
              <.icon name={option.icon} class="size-5" />
            </span>
            <span class="min-w-0 flex-1">
              <%!-- Phones: the short name, which fits half the width. --%>
              <span class="block truncate text-sm font-semibold">
                <span class="sm:hidden">{option.label}</span><span class="max-sm:hidden">{option.title}</span>
              </span>
              <span class="block truncate text-xs text-base-content/70 max-sm:hidden">
                {option.description}
              </span>
            </span>
            <span
              aria-hidden="true"
              class={[
                "size-[18px] shrink-0 rounded-full transition-all duration-150",
                if(@channel == option.key,
                  do: ["border-[5px]", option.radio],
                  else: "border-2 border-base-content/30"
                )
              ]}
            />
          </.link>
        </nav>

        <.form
          :if={@view == :diff}
          for={@pair_form}
          id="pair-form"
          phx-change="pair"
          aria-label="Plans to compare"
          class="grid w-full grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)] items-center gap-2 border-t border-base-300 pt-3 md:flex md:flex-wrap"
        >
          <.prefixed_select
            id="diff-from"
            name={@pair_form[:from].name}
            prefix="From"
            pad="pl-[3.25rem]"
            class="md:w-60"
          >
            <option
              :for={plan <- @plans}
              value={plan.key}
              selected={plan.key == @pair_form[:from].value}
            >
              {plan.label}
            </option>
          </.prefixed_select>
          <.link
            id="diff-swap"
            patch={@swap_path}
            aria-label="Swap the two plans"
            title="Swap the two plans"
            class="inline-flex size-9 cursor-pointer items-center justify-center rounded-lg border border-base-300 text-base-content/70 outline-none transition-colors duration-150 hover:border-base-content/30 hover:bg-base-200 hover:text-base-content focus-visible:ring-2 focus-visible:ring-primary"
          >
            <.icon name="hero-arrows-right-left-mini" class="size-4" />
          </.link>
          <.prefixed_select
            id="diff-to"
            name={@pair_form[:to].name}
            prefix="To"
            pad="pl-9"
            class="md:w-60"
          >
            <option
              :for={plan <- @plans}
              value={plan.key}
              selected={plan.key == @pair_form[:to].value}
            >
              {plan.label}
            </option>
          </.prefixed_select>
        </.form>
      </div>
    </div>
    """
  end

  @doc """
  The slim bar that takes over at the top of the window once the plan bar has
  scrolled away: what is on screen - the plan, all plans, or the two plans - as
  small selects that change it in place (no scrolling back up), and in the
  compare views a small channel toggle.

  It sits in a zero-height sticky box, so showing it moves nothing. It is shown
  while `<html>` has `data-plan-bar-gone`, which the plan bar's `PlanBarHeight`
  hook sets - on the root, outside LiveView's patches. Its height is published
  as `--plan-bar-h` for the sticky table header.
  """
  attr :view, :atom, required: true
  attr :plan, :map, required: true, doc: "the plan of the plan view"
  attr :from, :map, required: true
  attr :to, :map, required: true
  attr :channel, :atom, required: true
  attr :channel_path, :any, required: true, doc: "channel => URL"
  attr :plans, :list, required: true
  attr :plan_form, :any, required: true, doc: "the plan view's plan"
  attr :pair_form, :any, required: true, doc: "the diff view's From / To"
  attr :swap_path, :string, required: true, doc: "the diff view with its plans swapped"

  def compact_bar(assigns) do
    ~H"""
    <div class="sticky top-[env(safe-area-inset-top,0px)] z-30 h-0">
      <div
        id="compact-bar"
        class={[
          "absolute inset-x-0 top-0 -mx-1 bg-base-100 px-1 pt-2 pb-1",
          "invisible -translate-y-1 opacity-0 transition-[opacity,transform,visibility] duration-150",
          "[:root[data-plan-bar-gone]_&]:visible [:root[data-plan-bar-gone]_&]:translate-y-0 [:root[data-plan-bar-gone]_&]:opacity-100"
        ]}
      >
        <div class="flex items-center justify-between gap-3 rounded-xl border border-base-300 bg-base-100 py-1.5 pl-4 pr-1.5 shadow-sm">
          <%!-- What is on screen, changed in place: picking here never scrolls. --%>
          <div class="flex min-w-0 items-center gap-2 text-sm">
            <%= case @view do %>
              <% :plan -> %>
                <.form
                  for={@plan_form}
                  id="compact-plan-form"
                  phx-change="plan"
                  class="flex min-w-0 items-center gap-2"
                >
                  <label for="compact-plan" class="text-base-content/70">Plan</label>
                  <.compact_select id="compact-plan" name={@plan_form[:plan].name}>
                    <option
                      :for={plan <- @plans}
                      value={plan.key}
                      selected={plan.key == @plan_form[:plan].value}
                    >
                      {plan.label}
                    </option>
                  </.compact_select>
                </.form>
              <% :compare -> %>
                <span id="compact-context" class="truncate font-semibold">All plans</span>
              <% :diff -> %>
                <.form
                  for={@pair_form}
                  id="compact-pair-form"
                  phx-change="pair"
                  aria-label="Plans to compare"
                  class="flex min-w-0 items-center gap-1.5"
                >
                  <.compact_select
                    id="compact-from"
                    name={@pair_form[:from].name}
                    label="From"
                  >
                    <option
                      :for={plan <- @plans}
                      value={plan.key}
                      selected={plan.key == @pair_form[:from].value}
                    >
                      {plan.label}
                    </option>
                  </.compact_select>
                  <.link
                    id="compact-swap"
                    patch={@swap_path}
                    aria-label="Swap the two plans"
                    title="Swap the two plans"
                    class="inline-flex size-8 shrink-0 cursor-pointer items-center justify-center rounded-md border border-base-300 text-base-content/70 outline-none transition-colors duration-150 hover:border-base-content/30 hover:bg-base-200 hover:text-base-content focus-visible:ring-2 focus-visible:ring-primary"
                  >
                    <.icon name="hero-arrows-right-left-mini" class="size-4" />
                  </.link>
                  <.compact_select id="compact-to" name={@pair_form[:to].name} label="To">
                    <option
                      :for={plan <- @plans}
                      value={plan.key}
                      selected={plan.key == @pair_form[:to].value}
                    >
                      {plan.label}
                    </option>
                  </.compact_select>
                </.form>
            <% end %>
          </div>

          <%= if @view in [:compare, :diff] do %>
            <nav
              id="compact-channel"
              aria-label="Showing access via"
              class="flex shrink-0 items-stretch gap-0.5 rounded-lg border border-base-300 bg-base-200 p-0.5"
            >
              <.link
                :for={option <- channel_options()}
                id={"compact-channel-#{option.key}"}
                patch={@channel_path.(option.key)}
                aria-current={@channel == option.key && "true"}
                class={[
                  "inline-flex h-7 cursor-pointer items-center gap-1.5 whitespace-nowrap rounded-md px-2.5 text-xs font-semibold outline-none",
                  "transition-colors duration-150 focus-visible:ring-2 focus-visible:ring-offset-1",
                  option.ring,
                  if(@channel == option.key,
                    do: [option.fill, "text-white shadow-sm"],
                    else: "text-base-content/70 hover:bg-base-100 hover:text-base-content"
                  )
                ]}
              >
                <.icon name={option.icon} class="size-3.5" />
                <span class="max-sm:sr-only">{option.label}</span>
              </.link>
            </nav>
          <% else %>
            <span class="shrink-0 pr-2.5 text-xs text-base-content/70 max-sm:hidden">
              In Sanbase and via the API
            </span>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # A small native select for the slim bar: bold, borderless until hovered, with
  # its own chevron. `label` is for screen readers.
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, default: nil
  slot :inner_block, required: true

  defp compact_select(assigns) do
    ~H"""
    <span class="relative min-w-0">
      <label :if={@label} for={@id} class="sr-only">{@label}</label>
      <select
        id={@id}
        name={@name}
        class={[
          "h-8 w-full max-w-[11rem] cursor-pointer appearance-none truncate rounded-md border border-transparent bg-transparent pl-2 pr-7 text-sm font-semibold outline-none",
          "transition-colors duration-150 hover:border-base-300 hover:bg-base-200/60 focus:border-primary focus:ring-2 focus:ring-primary/20"
        ]}
      >
        {render_slot(@inner_block)}
      </select>
      <.icon
        name="hero-chevron-down-mini"
        class="pointer-events-none absolute right-1.5 top-1/2 size-4 -translate-y-1/2 text-base-content/50"
      />
    </span>
    """
  end

  # Each channel's own hue, from the category palette (not the access colours).
  # White on the filled icon tile is >= 4.5:1 (violet-600, sky-700).
  defp channel_options() do
    [
      %{
        key: :sanbase,
        label: "Sanbase",
        title: "Sanbase web app",
        description: "Charts, screeners and alerts at app.santiment.net",
        icon: "hero-computer-desktop-mini",
        card: "border-violet-600 bg-violet-500/10",
        fill: "bg-violet-600",
        radio: "border-violet-600",
        ring: "focus-visible:ring-violet-600"
      },
      %{
        key: :api,
        label: "API",
        title: "Santiment API",
        description: "GraphQL queries from your own code, with an API key",
        icon: "hero-code-bracket-mini",
        card: "border-sky-700 bg-sky-600/10",
        fill: "bg-sky-700",
        radio: "border-sky-700",
        ring: "focus-visible:ring-sky-700"
      }
    ]
  end

  defp plan_option_class(current?) do
    [
      "inline-flex h-9 cursor-pointer items-center whitespace-nowrap rounded-md px-3 text-sm outline-none max-md:shrink-0",
      "transition-colors duration-150 focus-visible:ring-2 focus-visible:ring-primary",
      if(current?,
        do: "bg-primary font-semibold text-primary-content shadow-sm",
        else: "text-base-content/80 hover:bg-base-100 hover:text-base-content"
      )
    ]
  end

  @doc """
  A segmented control of buttons sending `event` with `%{"option" => value}`.

  The option travels under its own key: LiveView's client also puts a button's
  `value` property in the payload as "value" (an empty string when the button
  has none), which would overwrite a `phx-value-value`. Each button also carries
  its option as its real `value`.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :event, :string, required: true
  attr :options, :list, required: true, doc: "`%{id, label, value, pressed?}`"
  attr :describedby, :string, default: nil

  def segmented_buttons(assigns) do
    ~H"""
    <div id={@id} role="group" aria-label={@label} class={["flex h-9 items-stretch", segmented_box()]}>
      <button
        :for={option <- @options}
        id={option.id}
        type="button"
        phx-click={@event}
        value={option.value}
        phx-value-option={option.value}
        aria-describedby={@describedby}
        aria-pressed={to_string(option.pressed?)}
        class={segment_class(option.pressed?)}
      >
        {option.label}
      </button>
    </div>
    """
  end

  defp segmented_box(), do: "gap-0.5 rounded-lg border border-base-300 bg-base-200 p-0.5"

  defp segment_class(current?) do
    [
      "inline-flex cursor-pointer items-center whitespace-nowrap rounded-md px-2.5 text-sm outline-none",
      "transition-colors duration-150 focus-visible:ring-2 focus-visible:ring-primary",
      if(current?,
        do: "bg-base-100 font-medium text-base-content shadow-sm",
        else: "text-base-content/70 hover:text-base-content"
      )
    ]
  end

  @doc "A native select with an inline prefix label and its own chevron."
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :prefix, :string, required: true
  attr :pad, :string, required: true, doc: "left padding class clearing the prefix"
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def prefixed_select(assigns) do
    ~H"""
    <div class={["relative min-w-0", @class]}>
      <label
        for={@id}
        class="pointer-events-none absolute inset-y-0 left-3 flex items-center text-xs font-medium text-base-content/60"
      >
        {@prefix}
      </label>
      <select
        id={@id}
        name={@name}
        class={[
          "h-9 w-full cursor-pointer appearance-none rounded-lg border border-base-300 bg-base-100 pr-8 text-sm outline-none",
          "transition-colors duration-150 hover:border-base-content/30 focus:border-primary focus:ring-2 focus:ring-primary/20",
          @pad
        ]}
      >
        {render_slot(@inner_block)}
      </select>
      <.icon
        name="hero-chevron-up-down-mini"
        class="pointer-events-none absolute right-2.5 top-1/2 size-4 -translate-y-1/2 text-base-content/50"
      />
    </div>
    """
  end

  @doc "On/off switch: a track with a knob."
  attr :id, :string, required: true
  attr :checked, :boolean, required: true
  attr :event, :string, required: true
  slot :inner_block, required: true

  def switch(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      role="switch"
      aria-checked={to_string(@checked)}
      phx-click={@event}
      class="group inline-flex h-9 cursor-pointer items-center gap-2 rounded-lg px-1 text-sm outline-none focus-visible:ring-2 focus-visible:ring-primary"
    >
      <span class={[
        "relative inline-flex h-5 w-9 shrink-0 items-center rounded-full transition-colors duration-150",
        if(@checked, do: "bg-primary", else: "bg-base-content/20 group-hover:bg-base-content/30")
      ]}>
        <span class={[
          "absolute left-0.5 size-4 rounded-full bg-base-100 shadow-sm transition-transform duration-150",
          @checked && "translate-x-4"
        ]} />
      </span>
      <span class="whitespace-nowrap text-base-content/80">{render_slot(@inner_block)}</span>
    </button>
    """
  end

  @variant_examples [
    {"_1h", "the last hour"},
    {"_24h", "the last 24 hours"},
    {"_7d", "the last 7 days"}
  ]

  @doc """
  Collapse / Expand variants. Hovering the control (either option or the icon)
  or keyboard focus on the icon opens a small explainer under it, after a short
  delay so passing over it does not flash it; it closes at once. Clicking an
  option does not keep it open; Esc on the icon closes it (focus moves to the
  first option).
  """
  attr :variants, :atom, required: true
  attr :example_hue, :string, required: true, doc: "the hue key of the On-chain category"

  def variants_switch(assigns) do
    hue = Enum.find(@hues, @other_hue, &(&1.key == assigns.example_hue))
    assigns = assign(assigns, tint: hue.tint, examples: @variant_examples)

    ~H"""
    <div class="group/variants relative flex items-center gap-1">
      <.segmented_buttons
        id="variants-switch"
        label="Variants"
        event="variants"
        describedby="variants-help-tooltip"
        options={[
          %{
            id: "variants-collapsed",
            label: "Collapse variants",
            value: "collapsed",
            pressed?: @variants == :collapsed
          },
          %{
            id: "variants-expanded",
            label: "Expand variants",
            value: "expanded",
            pressed?: @variants == :expanded
          }
        ]}
      />
      <button
        id="variants-help"
        type="button"
        aria-describedby="variants-help-tooltip"
        class="peer inline-flex size-7 cursor-pointer items-center justify-center rounded-full text-base-content/50 outline-none transition-colors duration-150 hover:text-base-content focus-visible:ring-2 focus-visible:ring-primary"
      >
        <.icon name="hero-information-circle-mini" class="size-4" />
        <span class="sr-only">About variants</span>
      </button>
      <div
        id="variants-help-tooltip"
        role="tooltip"
        data-dismiss="escape"
        class={
          [
            "invisible absolute left-0 top-full z-40 mt-3 w-[300px] max-w-[calc(100vw-2rem)]",
            # Covers the gap above it, so the pointer can move onto it without
            # leaving the hover (invisible, it takes no pointer events).
            "before:absolute before:inset-x-0 before:-top-3 before:h-3 before:content-['']",
            # Esc dismisses it (app.js) until the pointer leaves or focus moves.
            "data-dismissed:invisible! data-dismissed:opacity-0!",
            "rounded-xl border border-base-300 bg-base-100 p-3.5 text-base-content opacity-0 shadow-xl",
            "transition-opacity duration-0",
            "group-hover/variants:visible group-hover/variants:opacity-100 group-hover/variants:delay-150 group-hover/variants:duration-150",
            "peer-focus-visible:visible peer-focus-visible:opacity-100",
            "motion-reduce:transition-none"
          ]
        }
      >
        <span
          aria-hidden="true"
          class="absolute -top-1.5 left-10 size-3 rotate-45 border-l border-t border-base-300 bg-base-100"
        />
        <p data-part="title" class="text-sm font-semibold">What are variants?</p>
        <p data-part="summary" class="mt-1 text-xs leading-5 text-base-content/70">
          The same measurement computed over different time windows, listed as one row.
        </p>
        <div class="mt-2.5 rounded-lg bg-base-200/60 p-2.5">
          <p data-part="base" class="font-mono text-xs font-semibold">active_addresses</p>
          <ul class="mt-1.5 space-y-1">
            <li
              :for={{suffix, window} <- @examples}
              data-example={suffix}
              class="flex items-center gap-2 text-xs"
            >
              <code class={[
                "w-11 shrink-0 rounded px-1.5 py-0.5 text-center font-mono text-[11px]",
                @tint
              ]}>
                {suffix}
              </code>
              <span class="text-base-content/70">unique addresses active in {window}</span>
            </li>
          </ul>
        </div>
        <p data-part="footer" class="mt-2.5 text-xs text-base-content/70">
          Expand variants to list each one as its own row.
        </p>
      </div>
    </div>
    """
  end

  ## Table headers

  @doc """
  A sortable column header's link, with an indicator: up/down chevrons, muted,
  when the column is not the sort; one chevron in its direction when it is.
  """
  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :dir, :atom, default: nil, doc: "nil, or :asc / :desc when this is the sort column"
  attr :center?, :boolean, default: false
  attr :wrap?, :boolean, default: false, doc: "the label may wrap (narrow columns)"
  slot :inner_block, required: true

  def sort_link(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={@path}
      class={[
        "group/sort -mx-1 inline-flex max-w-full cursor-pointer items-center gap-1 rounded px-1 py-0.5 outline-none",
        if(@wrap?, do: "text-balance", else: "whitespace-nowrap"),
        "transition-colors duration-150 hover:bg-base-300/60 hover:text-base-content focus-visible:ring-2 focus-visible:ring-primary",
        @dir && "text-base-content",
        @center? && "justify-center"
      ]}
    >
      {render_slot(@inner_block)}
      <.icon
        name={
          case @dir do
            :asc -> "hero-chevron-up-mini"
            :desc -> "hero-chevron-down-mini"
            nil -> "hero-chevron-up-down-mini"
          end
        }
        class={
          if(@dir,
            do: "size-3.5 shrink-0 text-primary",
            else: "size-3.5 shrink-0 opacity-40 group-hover/sort:opacity-80"
          )
        }
      />
    </.link>
    """
  end

  ## Summary

  @doc """
  Per channel: how many metrics the selected plan includes, with what unlocks the
  rest. The Sanbase card of a Business plan names the Sanbase plan it includes.
  """
  attr :plan, :map, required: true
  attr :counts, :list, required: true, doc: "`%{key, label, included, total, missing}`"
  attr :unit, :any, required: true, doc: "count => \"metrics\" or \"metric variants\""

  attr :matching, :boolean,
    default: false,
    doc: "a search or category narrows the counts: they say \"matching\""

  attr :api_limits, :map, required: true, doc: "the plan's `api_call_limits/1`"

  def plan_summary(assigns) do
    ~H"""
    <div id="plan-summary" class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
      <div
        :for={count <- @counts}
        id={"summary-#{count.key}"}
        class="min-w-0 rounded-xl border border-base-300 bg-base-100 px-4 py-3 shadow-sm"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="min-w-0 truncate text-sm text-base-content/70">
            Included {lowercase_first(count.label)}
          </span>
          <span
            :if={count.key == :sanbase && @plan.includes}
            id="summary-sanbase-includes"
            class="shrink-0 whitespace-nowrap rounded-full bg-base-200 px-2 py-0.5 text-xs font-medium text-base-content/80"
          >
            {includes(@plan.includes)}
          </span>
        </div>
        <div class="mt-0.5 flex flex-wrap items-baseline gap-x-1">
          <span class="text-2xl font-bold tabular-nums">{delimit(count.included)}</span>
          <span class="text-sm text-base-content/70">
            of {delimit(count.total)} {if @matching, do: "matching"} {@unit.(count.total)}
          </span>
        </div>
        <div class="mt-0.5 text-xs text-base-content/70">
          <%= if count.included == count.total do %>
            Everything included
          <% else %>
            <span
              :for={{missing, index} <- Enum.with_index(count.missing)}
              id={"summary-#{count.key}-locked-#{missing.id}"}
            >
              {if index > 0, do: " · "}{delimit(missing.count)} {missing.text}
            </span>
          <% end %>
        </div>
      </div>
      <.api_calls_card plan={@plan} limits={@api_limits} />
    </div>
    """
  end

  # API plans' own hues, a ramp from Sanbase Max to Business Max (apart from the
  # access colours). Text on these tints stays base-content.
  @api_hues %{
    "sanbase_max" => %{
      key: "indigo",
      card: "border-indigo-500/30 bg-indigo-500/[0.06]",
      chip: "bg-indigo-500/15",
      pill: "bg-indigo-500/15"
    },
    "business_pro" => %{
      key: "purple",
      card: "border-purple-500/30 bg-purple-500/[0.06]",
      chip: "bg-purple-500/15",
      pill: "bg-purple-500/15"
    },
    "business_max" => %{
      key: "pink",
      card: "border-pink-500/30 bg-pink-500/[0.06]",
      chip: "bg-pink-500/15",
      pill: "bg-pink-500/15"
    }
  }

  # The plan view's API calls card: the monthly allowance, with per-hour and
  # per-minute limits; plans not meant for the API say so instead.
  attr :plan, :map, required: true
  attr :limits, :map, required: true

  defp api_calls_card(assigns) do
    assigns = assign(assigns, hue: Map.get(@api_hues, assigns.plan.key))

    ~H"""
    <div
      id="summary-api-calls"
      role="group"
      aria-label={@hue && "API calls: " <> MetricsAccessFormat.api_limits_label(@limits)}
      data-hue={@hue && @hue.key}
      class={[
        "min-w-0 rounded-xl border px-4 py-3 shadow-sm",
        if(@hue, do: @hue.card, else: "border-base-300 bg-base-100")
      ]}
    >
      <div class="text-sm text-base-content/70">API calls</div>
      <%= if @hue do %>
        <div data-part="month" class="mt-0.5 flex items-baseline gap-x-1">
          <span class="text-2xl font-bold tabular-nums">
            {MetricsAccessFormat.compact_count(@limits.month)}
          </span>
          <span class="text-sm text-base-content/70">{" / month"}</span>
        </div>
        <div class="mt-1 flex flex-wrap gap-1.5 text-xs tabular-nums">
          <span data-part="hour" class={["rounded-md px-1.5 py-0.5", @hue.chip]}>
            {MetricsAccessFormat.compact_count(@limits.hour)} / hour
          </span>
          <span data-part="minute" class={["rounded-md px-1.5 py-0.5", @hue.chip]}>
            {MetricsAccessFormat.compact_count(@limits.minute)} / min
          </span>
        </div>
      <% else %>
        <p class="mt-2 flex items-center gap-1.5 text-sm text-base-content/70">
          <.icon name="hero-no-symbol-mini" class="size-4 shrink-0 text-base-content/50" />
          Not meant for API access
        </p>
      <% end %>
    </div>
    """
  end

  @doc """
  A compare-view plan header's API limits pill (API channel only): monthly and
  per-minute calls, the full numbers in its title; "Not for API" for plans not
  meant for it. Wraps to two lines in a narrow column.
  """
  attr :plan, :string, required: true
  attr :limits, :map, required: true

  def api_limits_pill(assigns) do
    assigns = assign(assigns, hue: Map.get(@api_hues, assigns.plan))

    ~H"""
    <span
      id={"compare-limits-#{@plan}"}
      title={@hue && MetricsAccessFormat.api_limits_label(@limits)}
      class={[
        "mt-1 inline-flex flex-wrap justify-center gap-x-1 rounded-md px-1.5 py-0.5 text-[10px] font-medium leading-4",
        if(@hue, do: [@hue.pill, "text-base-content"], else: "bg-base-content/5 text-base-content/60")
      ]}
    >
      <%= if @hue do %>
        <span class="whitespace-nowrap">{MetricsAccessFormat.compact_count(@limits.month)}/mo</span>
        <%!-- Spaces inside the dot keep the text readable when copied; a flex
             item trims them on screen. --%>
        <span aria-hidden="true">{" · "}</span>
        <span class="whitespace-nowrap">{MetricsAccessFormat.compact_count(@limits.minute)}/min</span>
      <% else %>
        Not for API
      <% end %>
    </span>
    """
  end

  ## Access bar and cells

  @doc """
  The two-segment bar of one access value, one size everywhere on the page:
  64 x 8px, two fully rounded halves 4px apart. `role="img"`, labelled with the
  full text; `data-state`, `data-history` and `data-delay` name what it shows.
  With `focus`, only that half keeps its colour; the other is the empty grey of
  a locked half (the legend's examples and swatches). With `delta` (the diff
  view's second plan), a half that did not change fades, so the eye goes to the
  half that did; the words beside it say how.
  """
  attr :access, :any, required: true
  attr :label, :string, required: true
  attr :focus, :atom, default: nil, values: [nil, :history, :delay]

  attr :delta, :map,
    default: nil,
    doc: "`%{history: move, delay: move}`, each `:up`, `:down` or `:same`"

  def access_bar(assigns) do
    assigns = assign(assigns, bar_state(assigns.access))

    ~H"""
    <span
      role="img"
      aria-label={@label}
      data-state={@state}
      data-history={@history}
      data-delay={@delay}
      data-focus={@focus}
      data-history-move={@delta && @delta.history}
      data-delay-move={@delta && @delta.delay}
      class="relative inline-grid w-16 shrink-0 grid-cols-2 gap-1 align-middle"
      style="grid-template-columns: 1fr 1fr"
    >
      <span
        data-unfocused={@focus == :delay && "true"}
        class={[
          "block h-2 rounded-full",
          if(@focus == :delay, do: unfocused_fill(), else: fill(@state, @history, :history)),
          @delta && move_mark(@delta.history)
        ]}
      />
      <span
        data-unfocused={@focus == :history && "true"}
        class={[
          "block h-2 rounded-full",
          if(@focus == :history, do: unfocused_fill(), else: fill(@state, @delay, :delay)),
          @delta && move_mark(@delta.delay)
        ]}
      />
      <span
        :if={@state == "locked"}
        data-lockmark
        class="absolute left-1/2 top-1/2 flex -translate-x-1/2 -translate-y-1/2 rounded-sm bg-base-100 px-0.5 text-base-content/60"
      >
        <.icon name="hero-lock-closed-mini" class="size-3" />
      </span>
    </span>
    """
  end

  # The diff view's mark on one half of the second plan's bar.
  defp move_mark(:same), do: "opacity-30"
  defp move_mark(_moved), do: nil

  defp bar_state({:window, history, delay}) do
    %{
      state: "window",
      history: if(history, do: "limited", else: "full"),
      delay: if(delay, do: "delayed", else: "none")
    }
  end

  # Locked whether or not a listed plan unlocks it: the page sells no custom plans.
  defp bar_state({:locked, _plan}), do: %{state: "locked", history: nil, delay: nil}

  # The half a legend example is not about: thin diagonal stripes and a hairline,
  # in the text colour at low strength (so in both themes), distinct from a
  # locked half's solid grey.
  defp unfocused_fill() do
    [
      "bg-[repeating-linear-gradient(135deg,color-mix(in_oklab,var(--color-base-content)_22%,transparent)_0_2px,transparent_2px_4px)]",
      "shadow-[inset_0_0_0_1px_color-mix(in_oklab,var(--color-base-content)_22%,transparent)]"
    ]
  end

  defp fill("locked", _, _), do: "bg-base-content/10"
  defp fill("window", "full", :history), do: "bg-success"
  defp fill("window", "limited", :history), do: @amber_fill
  defp fill("window", "none", :delay), do: "bg-success"
  defp fill("window", "delayed", :delay), do: "bg-error"

  @doc """
  One channel cell of a plan-view row: the bar with its compact code centered
  under it, and for a cell locked behind a listed plan, that plan on a second
  line. The full wording is the cell's `title` and the bar's label.
  """
  attr :id, :string, required: true
  attr :access, :any, required: true
  attr :dates, :atom, required: true
  attr :today, Date, required: true

  def access_cell(assigns) do
    assigns =
      assign(assigns,
        label: MetricsAccessFormat.label(assigns.access, assigns.dates, assigns.today)
      )

    ~H"""
    <td
      id={@id}
      data-locked={locked?(@access) && "true"}
      title={@label}
      class={
        [
          "px-3 py-2.5 text-center align-middle md:px-4",
          # Below md: a narrow column, the bar level with the metric's name line.
          "max-md:px-1 max-md:pt-4 max-md:align-top max-md:last:pr-3"
        ]
      }
    >
      <.access_glyph access={@access} label={@label} dates={@dates} today={@today} />
      <span
        :if={match?({:locked, plan} when is_binary(plan), @access)}
        aria-hidden="true"
        class="block whitespace-nowrap text-[11px] leading-4 text-base-content/60 max-md:whitespace-normal max-md:text-[10px] max-md:leading-3"
      >
        {MetricsAccessFormat.plan_label(elem(@access, 1))}
      </span>
    </td>
    """
  end

  @doc """
  The bar and its compact code under it, centered as a unit: what every table
  cell shows, and the legend's examples, so they are identical. The code repeats
  the bar's label, so it is hidden from screen readers.
  """
  attr :access, :any, required: true
  attr :label, :string, required: true
  attr :dates, :atom, required: true
  attr :today, Date, required: true
  attr :compact?, :boolean, default: false, doc: ~s(drop "since " from an exact date)

  attr :focus, :atom,
    default: nil,
    values: [nil, :history, :delay],
    doc: "only this half is coloured and labelled; the other is grey, its code blank"

  attr :delta, :map, default: nil, doc: "see `access_bar/1`"

  def access_glyph(%{focus: focus} = assigns) when focus in [:history, :delay] do
    {:window, history, delay} = assigns.access
    history = MetricsAccessFormat.history_code(history, assigns.dates, assigns.today)

    history =
      if assigns.compact?, do: String.replace_prefix(history, "since ", ""), else: history

    delay = MetricsAccessFormat.delay_code(delay, assigns.dates, assigns.today) || "—"

    assigns =
      assign(assigns,
        left: if(focus == :history, do: history, else: ""),
        right: if(focus == :delay, do: delay, else: "")
      )

    ~H"""
    <div class="flex flex-col items-center gap-1">
      <.access_bar access={@access} label={@label} focus={@focus} />
      <.code_grid left={@left} right={@right} />
    </div>
    """
  end

  def access_glyph(assigns) do
    ~H"""
    <div class="flex flex-col items-center gap-1">
      <.access_bar access={@access} label={@label} delta={@delta} />
      <%= case MetricsAccessFormat.code_parts(@access, @dates, @today) do %>
        <% {history, delay} -> %>
          <.code_grid
            left={if(@compact?, do: String.replace_prefix(history, "since ", ""), else: history)}
            right={delay}
          />
        <% single -> %>
          <span
            aria-hidden="true"
            data-part="code"
            class="whitespace-nowrap text-xs leading-4 text-base-content/70"
          >
            {if single == :full, do: "Full", else: "Locked"}
          </span>
      <% end %>
    </div>
    """
  end

  # Two texts under the two halves of a bar. A long left text (exact dates)
  # ends at the left half's edge and grows to the left (unsafe end alignment:
  # grid would otherwise fall back to start alignment when it overflows), so it
  # never runs into the right one. The hidden dot
  # keeps the copied text readable.
  attr :left, :string, required: true
  attr :right, :string, required: true
  attr :class, :any, default: "text-xs leading-4 tabular-nums text-base-content/70"

  defp code_grid(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      data-part="code"
      class={["relative grid w-16 grid-cols-2 gap-1", @class]}
      style="grid-template-columns: 1fr 1fr"
    >
      <span
        data-blank={@left == "" && "true"}
        class={[
          "whitespace-nowrap",
          if(String.length(@left) > 4,
            do: "[justify-self:unsafe_end] text-right",
            else: "justify-self-center"
          )
        ]}
      >
        {@left}<span :if={@left != "" and @right != ""} class="sr-only"> · </span>
      </span>
      <span data-blank={@right == "" && "true"} class="justify-self-center whitespace-nowrap">
        {@right}
      </span>
    </span>
    """
  end

  @doc "One plan cell of a compare-view row: the bar and its compact code."
  attr :id, :string, required: true
  attr :plan, :string, required: true
  attr :access, :any, required: true
  attr :dates, :atom, required: true
  attr :today, Date, required: true

  def compare_cell(assigns) do
    assigns =
      assign(assigns,
        label: MetricsAccessFormat.label(assigns.access, assigns.dates, assigns.today)
      )

    ~H"""
    <td
      id={@id}
      data-plan={@plan}
      data-locked={locked?(@access) && "true"}
      title={@label}
      class="px-3 py-2.5 text-center align-middle"
    >
      <.access_glyph access={@access} label={@label} dates={@dates} today={@today} />
    </td>
    """
  end

  @doc """
  A cell pinned to the left edge of a horizontally scrolling table, opaque so
  the columns scroll under it, with a hairline on its right. Its background
  follows the row's hover tint.
  """
  def sticky_cell() do
    [
      "sticky left-0 z-10 bg-base-100 shadow-[1px_0_0_var(--color-base-300)]",
      "group-hover:bg-[color-mix(in_oklab,var(--color-base-200)_50%,var(--color-base-100))]"
    ]
  end

  @doc """
  The table header, stuck under the slim bar (`compact_bar/1`, its height in
  `--plan-bar-h`, published by the plan bar's `PlanBarHeight` hook) while the
  rows scroll. It tucks 1px under the bar,
  so no row ever shows between the two. Above the rows, below the plan bar.
  From md only: below it the table scrolls sideways in its own box, and a
  sticky header would be offset inside that box.
  """
  def sticky_thead() do
    "md:sticky md:top-[calc(var(--plan-bar-h,5.5rem)_+_env(safe-area-inset-top,0px)_-_1px)] md:z-20 text-xs text-base-content/70"
  end

  @doc """
  A column header cell: fully opaque (rows scroll under it), its bottom hairline
  an inset shadow, so it is drawn inside the cell and travels with it.
  """
  def header_cell() do
    "bg-base-200 shadow-[inset_0_-1px_0_var(--color-base-300)]"
  end

  @doc "The header cell over `sticky_cell/0`: also pinned to the left edge."
  def sticky_header_cell() do
    "sticky left-0 z-10 bg-base-200 shadow-[inset_-1px_0_0_var(--color-base-300),inset_0_-1px_0_var(--color-base-300)]"
  end

  @key_states [
    {"full", {:window, nil, nil}},
    {"limited", {:window, 730, nil}},
    {"both", {:window, 365, 30}},
    {"delayed", {:window, nil, 30}},
    {"locked", {:locked, nil}}
  ]

  @doc """
  The caption row of a table's sticky header: what the table shows, a key to the
  bars (the same cells as the table: bar and aligned code) and a "What do these
  mean?" popover with the definitions. Below lg only the label and the button
  show.
  """
  attr :colspan, :integer, required: true
  attr :today, Date, required: true

  slot :inner_block, required: true

  def caption_row(assigns) do
    assigns = assign(assigns, states: @key_states)

    ~H"""
    <tr>
      <th
        colspan={@colspan}
        class={[
          "relative rounded-t-xl bg-base-100 px-4 py-2 text-left font-normal shadow-[inset_0_-1px_0_var(--color-base-300)]"
        ]}
      >
        <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
          <p id="table-caption" class="text-xs text-base-content/70">{render_slot(@inner_block)}</p>
          <div
            id="bar-key"
            class="flex min-w-0 max-w-full flex-wrap items-center justify-end gap-x-4 gap-y-2 text-xs text-base-content/70"
          >
            <span id="bar-key-label" class="whitespace-nowrap">
              Each bar: <span class="font-medium text-base-content/80">History · Delay</span>
            </span>
            <span :for={{key, access} <- @states} data-key={key} class="hidden xl:inline-flex">
              <.access_glyph
                access={access}
                label={MetricsAccessFormat.label(access, :relative, @today)}
                dates={:relative}
                today={@today}
              />
            </span>
            <%!-- Not positioned: the dialog's containing block is the caption cell,
                 so it spans from the cell's right edge. Button and dialog share
                 this wrapper, so a click on the button is not a click away. --%>
            <div phx-click-away={hide_bar_help()}>
              <button
                id="bar-help-button"
                type="button"
                aria-expanded="false"
                aria-controls="bar-help"
                phx-click={toggle_bar_help()}
                class="cursor-pointer whitespace-nowrap rounded text-xs font-medium text-[color-mix(in_oklab,var(--color-primary)_75%,var(--color-base-content))] underline-offset-2 outline-none hover:underline focus-visible:ring-2 focus-visible:ring-primary"
              >
                What do these mean?
              </button>
              <.bar_help today={@today} />
            </div>
          </div>
        </div>
      </th>
    </tr>
    """
  end

  # The "What do these mean?" popover, anchored in the sticky caption cell, so it
  # opens right under the button whether or not the header is stuck, and never
  # changes the page's layout or scroll position: it is absolutely positioned,
  # its height capped to the viewport below the sticky header (scrolling inside),
  # and focus moves without scrolling. The close button or a click outside close
  # it; so does Esc, through app.js, only while it is open (`data-dismiss`), and
  # focus goes back to the button. Below lg it is a bottom sheet.
  attr :today, Date, required: true

  defp bar_help(assigns) do
    ~H"""
    <div
      id="bar-help"
      role="dialog"
      data-dismiss="escape"
      data-on-escape={hide_bar_help()}
      data-return-focus="bar-help-button"
      aria-label="What the bars mean"
      tabindex="-1"
      class={
        [
          "z-40 hidden w-[560px] max-w-[calc(100vw-2rem)] shrink-0 overflow-y-auto rounded-xl border border-base-300 bg-base-100 p-5",
          "text-left font-normal normal-case tracking-normal text-base-content shadow-xl outline-none",
          "absolute right-4 top-full mt-1 [overflow-anchor:none]",
          "max-h-[calc(100vh-var(--plan-bar-h,5.5rem)-8rem)]",
          # Below md: a bottom sheet, clear of the sticky plan bar at the top.
          "max-md:fixed max-md:inset-x-4 max-md:bottom-4 max-md:top-auto max-md:mt-0 max-md:w-auto",
          "max-md:max-h-[calc(100dvh-var(--plan-bar-h,5.5rem)-2rem)]"
        ]
      }
    >
      <span
        aria-hidden="true"
        class="absolute -top-1.5 right-10 hidden size-3 rotate-45 border-l border-t border-base-300 bg-base-100 lg:block"
      />
      <button
        id="bar-help-close"
        type="button"
        aria-label="Close"
        phx-click={hide_bar_help() |> focus_without_scroll("#bar-help-button")}
        class="absolute right-3 top-3 inline-flex size-7 cursor-pointer items-center justify-center rounded-md text-base-content/60 outline-none transition-colors duration-150 hover:bg-base-200 hover:text-base-content focus-visible:ring-2 focus-visible:ring-primary"
      >
        <.icon name="hero-x-mark-mini" class="size-4" />
      </button>
      <div class="grid gap-6 md:grid-cols-2">
        <.help_section
          term="history"
          title="History — left half"
          definition="How far back the data goes on this plan."
          examples={[
            {"full", {:window, nil, nil}, :relative,
             "all data since the metric started is accessible"},
            {"2y", {:window, 730, nil}, :relative,
             "only the last 2 years are accessible; older data is not"},
            {"1y", {:window, 365, nil}, :relative,
             "only the last 1 year is accessible; older data is not"},
            {"exact", {:window, 730, nil}, :exact,
             "only data from #{Calendar.strftime(Date.add(@today, -730), "%b %Y")} on is accessible; older data is not"}
          ]}
          today={@today}
        />
        <.help_section
          term="delay"
          title="Delay — right half"
          definition="Whether the plan holds back the newest data."
          examples={[
            {"none", {:window, nil, nil}, :relative,
             "nothing held back: data up to the latest computed point is accessible"},
            {"delayed", {:window, nil, 30}, :relative,
             "the latest 30 days are not accessible; data ends 30 days before today"}
          ]}
          today={@today}
        />
      </div>

      <div class="mt-4 border-t border-base-300 pt-4">
        <div data-guide="locked" class="grid grid-cols-[64px_1fr] items-center gap-x-4 text-xs">
          <.access_glyph
            access={{:locked, nil}}
            label="Locked"
            dates={:relative}
            today={@today}
          />
          <span class="text-base-content/70">
            Not on this plan — the plan view names the plan that unlocks it
          </span>
        </div>
      </div>

      <p data-part="computation" class="mt-4 flex gap-1.5 text-xs leading-5 text-base-content/60">
        <.icon name="hero-information-circle-mini" class="mt-0.5 size-3.5 shrink-0" />
        <span>
          No delay doesn't mean instant: each metric still has its normal computation time, from minutes to a day.
        </span>
      </p>
    </div>
    """
  end

  # The JS commands set display and aria-expanded on the client, so both survive
  # LiveView's patches.
  defp toggle_bar_help() do
    JS.toggle(to: "#bar-help")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#bar-help-button")
    |> focus_without_scroll("#bar-help")
  end

  # JS.focus would scroll the target into view; app.js focuses on this event
  # with `preventScroll`.
  defp focus_without_scroll(js, selector), do: JS.dispatch(js, "metrics:focus", to: selector)

  defp hide_bar_help() do
    JS.hide(to: "#bar-help")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#bar-help-button")
  end

  attr :term, :string, required: true
  attr :title, :string, required: true
  attr :definition, :string, required: true
  attr :examples, :list, required: true, doc: "`{key, access, dates mode, meaning}`"
  attr :today, Date, required: true

  defp help_section(assigns) do
    ~H"""
    <section data-term={@term}>
      <h3 class="flex items-center gap-3 text-sm font-semibold">
        <.access_bar
          access={{:window, nil, nil}}
          label={@title}
          focus={String.to_existing_atom(@term)}
        />
        {@title}
      </h3>
      <p data-part="definition" class="mt-1.5 text-sm text-base-content/80">{@definition}</p>
      <ul class="mt-3 grid grid-cols-[64px_1fr] items-center gap-x-4 gap-y-3">
        <li :for={{key, access, mode, meaning} <- @examples} data-example={key} class="contents">
          <%!-- Only the section's half is lit and labelled, and the bar's label
               is the explanation next to it. --%>
          <.access_glyph
            access={access}
            label={meaning}
            dates={mode}
            today={@today}
            compact?={true}
            focus={String.to_existing_atom(@term)}
          />
          <span data-part="meaning" class="text-xs text-base-content/70">{meaning}</span>
        </li>
      </ul>
    </section>
    """
  end

  @doc """
  A channel's name in the compare view, bold in that channel's hue (the same as
  its option in the channel toggle), readable (>= 5.4:1) in both themes.
  """
  attr :channel, :atom, required: true

  def channel_word(assigns) do
    ~H"""
    <span
      data-channel={@channel}
      class={[
        "font-semibold",
        if(@channel == :api,
          do: "text-[color-mix(in_oklab,var(--color-sky-600)_75%,var(--color-base-content))]",
          else: "text-[color-mix(in_oklab,var(--color-violet-500)_75%,var(--color-base-content))]"
        )
      ]}
    >{if @channel == :api, do: "API", else: "Sanbase"}</span>
    """
  end

  @doc """
  A channel as a filled pill in its colour, with its icon: "in the Sanbase web
  app" or "via the API" - capitalized with `leading?`, as a tag in front of a
  sentence. For sentences that must not be misread as covering both.
  """
  attr :channel, :atom, required: true
  attr :id, :string, default: nil
  attr :leading?, :boolean, default: false

  def channel_badge(assigns) do
    ~H"""
    <span
      id={@id}
      data-channel={@channel}
      class={[
        "inline-flex items-center gap-1.5 whitespace-nowrap rounded-full px-2.5 py-0.5 align-middle text-sm font-semibold text-white",
        if(@channel == :api, do: "bg-sky-700", else: "bg-violet-600")
      ]}
    >
      <.icon
        name={if @channel == :api, do: "hero-code-bracket-mini", else: "hero-computer-desktop-mini"}
        class="size-4"
      />
      {channel_phrase(@channel, @leading?)}
    </span>
    """
  end

  defp channel_phrase(:api, false), do: "via the API"
  defp channel_phrase(:api, true), do: "Via the API"
  defp channel_phrase(:sanbase, false), do: "in the Sanbase web app"
  defp channel_phrase(:sanbase, true), do: "In the Sanbase web app"

  @doc """
  What the other channel changes between the two plans, when it does: the diff
  view shows one channel, and a pair can differ a lot in the other one (Sanbase
  Max and Business Max are the same in Sanbase, not via the API).
  """
  attr :id, :string, required: true
  attr :channel, :atom, required: true, doc: "the other channel"
  attr :from, :map, required: true
  attr :to, :map, required: true
  attr :upgrade?, :boolean, required: true
  attr :parts, :list, required: true, doc: "what changes, in phrases"
  attr :path, :string, required: true, doc: "the diff view in the other channel"

  def other_channel_note(assigns) do
    ~H"""
    <div
      :if={@parts != []}
      id={@id}
      data-channel={@channel}
      class="flex flex-wrap items-center gap-x-4 gap-y-2 rounded-xl border border-base-300 bg-base-200/50 px-4 py-3 text-left text-sm leading-6"
    >
      <.icon
        name="hero-arrows-right-left-mini"
        class="mt-1 size-4 shrink-0 self-start text-base-content/50 max-sm:hidden"
      />
      <%!-- At least 18rem wide (or the whole row), so on a phone the button
           wraps under the text instead of squeezing it. --%>
      <p class="min-w-[min(100%,18rem)] flex-1 text-base-content/80">
        <%!-- First what is on screen, then the other channel: the note is about
             the channel not selected, and must not read as about this one. --%>
        <span id={"#{@id}-current"} class="block text-base-content/70">
          You are looking at access {channel_phrase(selected(@channel), false)}.
        </span>
        <span class="font-semibold text-base-content">
          {channel_phrase(@channel, true)}, {@to.label} gives {if @upgrade?,
            do: "much more",
            else: "less"} than {@from.label}:
        </span>
        {join_phrases(@parts)}.
      </p>
      <.link
        id={"#{@id}-link"}
        patch={@path}
        class={[
          "inline-flex shrink-0 cursor-pointer items-center gap-1.5 rounded-lg px-3 py-1.5 text-sm font-semibold text-white shadow-sm outline-none",
          "transition-opacity duration-150 hover:opacity-90 focus-visible:ring-2 focus-visible:ring-offset-1",
          if(@channel == :api,
            do: "bg-sky-700 focus-visible:ring-sky-700",
            else: "bg-violet-600 focus-visible:ring-violet-600"
          )
        ]}
      >
        <.icon
          name={if @channel == :api, do: "hero-code-bracket-mini", else: "hero-computer-desktop-mini"}
          class="size-4"
        /> Switch to {if @channel == :api, do: "the API", else: "the Sanbase web app"}
      </.link>
    </div>
    """
  end

  defp selected(:api), do: :sanbase
  defp selected(:sanbase), do: :api

  defp join_phrases([only]), do: only

  defp join_phrases(phrases) do
    {init, [last]} = Enum.split(phrases, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  ## Rows

  @doc "The metric cell: technical name, display name, variants and search matches."
  attr :item, :map, required: true

  attr :crumb?, :boolean,
    default: false,
    doc: "the category breadcrumb under the names (the plan view)"

  attr :sticky?, :boolean,
    default: false,
    doc: "stays at the left edge while the columns after it scroll"

  attr :changes, :list,
    default: nil,
    doc: "the diff view's change chips, shown under the names below md"

  def metric_cell(assigns) do
    ~H"""
    <td
      data-sticky={@sticky? && "true"}
      class={
        [
          # Below md the table scrolls sideways, so the column keeps a readable
          # width; from md it takes what the fixed-width columns leave.
          "min-w-0 px-3 py-2.5 align-middle text-sm leading-5 max-md:min-w-[10rem] md:px-4",
          # Plan view below md: the stacked row's first line, across both columns.
          @sticky? && sticky_cell()
        ]
      }
    >
      <%!-- The metric's documentation, when it has a page; the bare name otherwise. --%>
      <a
        :if={@item.docs_url}
        id={"#{@item.id}-docs"}
        href={@item.docs_url}
        target="_blank"
        rel="noopener noreferrer"
        title="Open the documentation"
        class="group/docs block break-words font-medium underline-offset-2 hover:text-primary hover:underline"
      >
        <.breakable_name name={@item.primary} /><.icon
          name="hero-arrow-up-right-mini"
          class="ml-0.5 size-3.5 align-[-2px] text-base-content/40 transition-colors duration-150 group-hover/docs:text-primary"
        />
      </a>
      <div :if={!@item.docs_url} id={"#{@item.id}-name"} class="break-words font-medium">
        <.breakable_name name={@item.primary} />
      </div>
      <div class="text-xs text-base-content/70">{@item.name}</div>
      <.change_chips
        :if={@changes}
        labels={@changes}
        class="mt-1.5 md:hidden"
      />
      <div :if={@crumb?} class="mt-1">
        <.category_crumb
          id={"#{@item.id}-category"}
          category={@item.category}
          group={@item.group}
          hue={@item.hue}
          small?={true}
        />
      </div>
      <details :if={@item.variants != []} class="group/variants text-xs">
        <summary class="w-fit cursor-pointer list-none text-base-content/70 hover:text-base-content [&::-webkit-details-marker]:hidden">
          +{length(@item.variants)} {if length(@item.variants) == 1,
            do: "variant",
            else: "variants"}
          <.icon
            name="hero-chevron-down-mini"
            class="size-3.5 transition-transform duration-150 group-open/variants:rotate-180"
          />
        </summary>
        <ul class="mt-1 space-y-0.5 break-all text-base-content/70">
          <li :for={variant <- @item.variants}>
            <a
              :if={@item.variant_docs[variant]}
              href={@item.variant_docs[variant]}
              target="_blank"
              rel="noopener noreferrer"
              class="underline-offset-2 hover:text-primary hover:underline"
            >
              {variant}
            </a>
            <span :if={!@item.variant_docs[variant]}>{variant}</span>
          </li>
        </ul>
      </details>
      <div :if={@item.matched != []} id={"#{@item.id}-matched"} class="mt-1 text-xs">
        <span class="text-base-content/70">Matches:</span>
        <span :for={metric <- @item.matched} class="ml-1 break-all font-medium text-primary">
          {metric}
        </span>
      </div>
    </td>
    """
  end

  @doc """
  Category and group as one compact breadcrumb on a near-white surface: a left
  edge in the category's hue, the category, then an arrow in the same hue
  leading into the group. Nothing trails the last segment.
  """
  attr :id, :string, required: true
  attr :category, :string, required: true
  attr :group, :string, default: nil
  attr :hue, :string, required: true
  attr :small?, :boolean, default: false

  def category_crumb(assigns) do
    other? = assigns.category == "Other"
    hue = if other?, do: @other_hue, else: Enum.find(@hues, @other_hue, &(&1.key == assigns.hue))

    assigns = assign(assigns, hue: hue, other?: other?)

    ~H"""
    <div
      id={@id}
      role="img"
      aria-label={
        if(@group, do: "Category: #{@category}, group: #{@group}", else: "Category: #{@category}")
      }
      data-hue={@hue.key}
      class={
        [
          # Wraps rather than overflow: the group (with its arrow) drops to the
          # next line when the cell is too narrow, and a long name breaks.
          "inline-flex max-w-full flex-wrap items-center gap-x-1 rounded-md border border-l-2 border-base-300 bg-base-100 pl-2 pr-2.5",
          @hue.edge,
          if(@small?,
            do: "min-h-[18px] py-px text-[11px] leading-4",
            else: "min-h-[22px] py-0.5 text-xs leading-4"
          )
        ]
      }
    >
      <span class={[
        "min-w-0 [overflow-wrap:anywhere]",
        if(@other?, do: "italic text-base-content/70", else: "font-medium text-base-content")
      ]}>
        {@category}
      </span>
      <span :if={@group && !@other?} class="inline-flex min-w-0 items-center gap-1">
        <.icon name="hero-chevron-right-mini" class={"size-3.5 shrink-0 #{@hue.arrow}"} />
        <span class="min-w-0 text-base-content/80 [overflow-wrap:anywhere]">{@group}</span>
      </span>
    </div>
    """
  end

  # A technical name that wraps only after its underscores ("aave_v2_<wbr>…"),
  # never mid-word; `break-words` on the link is the last resort for one very
  # long segment. Below md only: split text shapes slightly differently, so from
  # md the name stays one plain text node (desktop renders exactly as before).
  # Each part is its own span: no whitespace between them.
  attr :name, :string, required: true

  defp breakable_name(assigns) do
    assigns = assign(assigns, parts: name_parts(assigns.name))

    ~H"""
    <span class="max-md:hidden">{@name}</span><span class="md:hidden"><span :for={part <- @parts}>{part}<wbr /></span></span>
    """
  end

  # "a_b_c" => ["a_", "b_", "c"]
  defp name_parts(name) do
    [last | rest] = name |> String.split("_") |> Enum.reverse()
    Enum.reverse([last | Enum.map(rest, &(&1 <> "_"))])
  end

  @doc "A metric row of the plan view."
  attr :item, :map, required: true
  attr :channels, :list, required: true
  attr :dates, :atom, required: true
  attr :today, Date, required: true

  def metric_row(assigns) do
    ~H"""
    <tr
      id={@item.id}
      data-kind="row"
      data-locked={@item.locked? && "true"}
      class={[
        "border-b border-base-200 transition-colors duration-150 last:border-b-0 hover:bg-base-200/50",
        @item.locked? && "bg-base-200/40"
      ]}
    >
      <.metric_cell item={@item} crumb?={true} />
      <.access_cell
        :for={channel <- @channels}
        id={"#{@item.id}-#{channel.key}"}
        access={@item.access[channel.key]}
        dates={@dates}
        today={@today}
      />
    </tr>
    """
  end

  @doc "A metric row of the compare view: one cell per plan, in the chosen channel."
  attr :item, :map, required: true
  attr :dates, :atom, required: true
  attr :today, Date, required: true

  def compare_row(assigns) do
    ~H"""
    <tr
      id={@item.id}
      data-kind="row"
      class="group border-b border-base-200 transition-colors duration-150 last:border-b-0 hover:bg-base-200/50"
    >
      <.metric_cell item={@item} sticky?={true} />
      <.compare_cell
        :for={{plan, access} <- @item.cells}
        id={"#{@item.id}-#{plan}"}
        plan={plan}
        access={access}
        dates={@dates}
        today={@today}
      />
    </tr>
    """
  end

  @doc """
  The diff view's summary: what the second plan gives over the first, as tiles -
  metrics gained, history and delay, API calls, and the rows with the same access.
  """
  attr :summary, :map, required: true, doc: "`SanbaseWeb.MetricsAccessDiff.summary/4`"
  attr :from, :map, required: true, doc: "the first plan"
  attr :to, :map, required: true, doc: "the second plan"
  attr :from_limits, :map, required: true
  attr :to_limits, :map, required: true
  attr :channel, :atom, required: true
  attr :changes, :atom, required: true, doc: "`:only` hides the rows with the same access"

  attr :show_same_path, :string,
    default: nil,
    doc: "the view with Only differences off, linked from the same-access tile"

  attr :unit, :any, required: true, doc: "count => \"metrics\" or \"metric variants\""

  attr :matching, :boolean,
    default: false,
    doc: "a search or category narrows the counts"

  def diff_summary(assigns) do
    assigns = assign(assigns, tiles: diff_tiles(assigns))

    ~H"""
    <section
      id="diff-summary"
      aria-labelledby="diff-summary-title"
      class="rounded-xl border border-base-300 bg-base-100 p-3 shadow-sm md:p-4"
    >
      <h2 id="diff-summary-title" class="mb-3 text-sm text-base-content/70">
        <%= if @from.key == @to.key do %>
          Pick two different plans to see what changes.
        <% else %>
          <%= if upgrade?(@from, @to) do %>
            What <span class="font-semibold text-base-content">{@to.label}</span>
            adds over <span class="font-semibold text-base-content">{@from.label}</span>
          <% else %>
            What you lose going from
            <span class="font-semibold text-base-content">{@from.label}</span>
            to <span class="font-semibold text-base-content">{@to.label}</span>
          <% end %>
          {if @channel == :api, do: "via the", else: "in the"}
          <.channel_word channel={@channel} />{if @channel == :sanbase, do: " web app"}{if @matching,
            do: " (matching metrics only)"}
        <% end %>
      </h2>
      <div class="grid grid-cols-2 gap-2 sm:grid-cols-[repeat(auto-fit,minmax(10rem,1fr))] md:gap-3">
        <div
          :for={tile <- @tiles}
          id={"diff-tile-#{tile.id}"}
          data-tone={tile.tone}
          class={["min-w-0 rounded-xl border px-3 py-2.5 md:px-4 md:py-3", tile_class(tile)]}
        >
          <div class={[
            "text-2xl font-bold leading-tight tabular-nums md:text-[1.75rem]",
            tile_value_class(tile.tone)
          ]}>
            {tile.value}
          </div>
          <div class="mt-0.5 text-sm leading-5 text-base-content/70">
            {tile.label}
            <.link
              :if={(tile.id == :same and @changes == :only and @show_same_path) && tile.value != "0"}
              id="diff-show-same"
              patch={@show_same_path}
              class="ml-1 whitespace-nowrap font-medium text-primary underline-offset-2 hover:underline"
            >
              Show them
            </.link>
          </div>
        </div>
      </div>
    </section>
    """
  end

  defp upgrade?(from, to) do
    keys = Enum.map(PlanMetricAccess.plans(), & &1.key)
    Enum.find_index(keys, &(&1 == to.key)) > Enum.find_index(keys, &(&1 == from.key))
  end

  defp diff_tiles(%{from: %{key: key}, to: %{key: key}}), do: []

  defp diff_tiles(assigns) do
    %{summary: s, to: to, unit: unit, from_limits: from_limits, to_limits: to_limits} = assigns

    metric_tiles = [
      {:new, s.new, :gain, "#{unit.(s.new)} unlocked on #{to.label}"},
      {:more_history, s.more_history, :gain, "get more history"},
      {:fresher, s.fresher, :gain, "get fresher data"},
      {:lost, s.lost, :loss, "locked on #{to.label}"},
      {:less_history, s.less_history, :loss, "lose history"},
      {:staler, s.staler, :loss, "get a longer delay"}
    ]

    api_tiles = [
      {:calls_month, from_limits.month, to_limits.month, "API calls a month"},
      {:calls_minute, from_limits.minute, to_limits.minute, "API calls a minute"}
    ]

    same_label = "same access on both plans"

    Enum.flat_map(metric_tiles, fn
      {_id, 0, _tone, _label} -> []
      {id, n, tone, label} -> [%{id: id, value: delimit(n), tone: tone, label: label}]
    end) ++
      Enum.flat_map(api_tiles, fn
        {_id, same, same, _label} ->
          []

        {id, from, to_count, label} ->
          [
            %{
              id: id,
              value: signed_count(to_count - from),
              tone: if(to_count > from, do: :api, else: :loss),
              label:
                "#{label} (#{MetricsAccessFormat.compact_count(from)} → #{MetricsAccessFormat.compact_count(to_count)})",
              hue: Map.get(@api_hues, to.key)
            }
          ]
      end) ++
      [%{id: :same, value: delimit(s.same), tone: :same, label: same_label}]
  end

  defp signed_count(n) when n > 0, do: "+" <> MetricsAccessFormat.compact_count(n)
  defp signed_count(n), do: "−" <> MetricsAccessFormat.compact_count(-n)

  defp tile_class(%{tone: :api, hue: %{card: card}}), do: card
  defp tile_class(%{tone: :same}), do: "border-base-300 bg-base-200/40"
  defp tile_class(_tile), do: "border-base-300 bg-base-100"

  defp tile_value_class(:gain),
    do: "text-[color-mix(in_oklab,var(--color-success)_80%,var(--color-base-content))]"

  defp tile_value_class(:loss),
    do: "text-[color-mix(in_oklab,var(--color-error)_85%,var(--color-base-content))]"

  defp tile_value_class(:same), do: "text-base-content/60"
  defp tile_value_class(:api), do: "text-base-content"

  @doc """
  A metric row of the diff view: the first plan's cell, an arrow, the second
  plan's cell with its unchanged half faded (when only one half moved), and what
  changes in words. A row with the
  same access on both plans (Only differences off) is faded.
  """
  attr :item, :map, required: true
  attr :dates, :atom, required: true
  attr :today, Date, required: true

  def diff_row(assigns) do
    ~H"""
    <tr
      id={@item.id}
      data-kind="row"
      data-change={@item.change.kind}
      class={[
        "group border-b border-base-200 transition-colors duration-150 last:border-b-0 hover:bg-base-200/50",
        @item.same? && "bg-base-200/30"
      ]}
    >
      <.metric_cell item={@item} crumb?={true} changes={@item.labels} />
      <.diff_cell
        id={"#{@item.id}-from"}
        access={@item.from}
        dim?={@item.same?}
        dates={@dates}
        today={@today}
      />
      <td aria-hidden="true" class="px-0 text-center align-middle text-base-content/40">
        <.icon name="hero-arrow-right-mini" class="size-4 max-md:hidden" />
      </td>
      <.diff_cell
        id={"#{@item.id}-to"}
        access={@item.to}
        dim?={@item.same?}
        edge?={true}
        delta={
          @item.change.kind in [:better, :worse, :mixed] &&
            Map.take(@item.change, [:history, :delay])
        }
        dates={@dates}
        today={@today}
      />
      <%!-- Below md the arrow column and this one are zero wide and empty (see
           the table's colgroup); the chips go under the metric name instead. --%>
      <td id={"#{@item.id}-changes"} class="px-3 py-2.5 align-middle max-md:p-0 md:px-4">
        <.change_chips labels={@item.labels} class="max-md:hidden" />
      </td>
    </tr>
    """
  end

  attr :id, :string, required: true
  attr :access, :any, required: true
  attr :dim?, :boolean, default: false

  attr :edge?, :boolean,
    default: false,
    doc: "the last visible cell below md: inset from the edge"

  attr :delta, :any, default: nil
  attr :dates, :atom, required: true
  attr :today, Date, required: true

  defp diff_cell(assigns) do
    assigns =
      assign(assigns,
        label: MetricsAccessFormat.label(assigns.access, assigns.dates, assigns.today),
        delta: assigns.delta || nil
      )

    ~H"""
    <td
      id={@id}
      data-locked={locked?(@access) && "true"}
      title={@label}
      class={
        [
          "px-2 py-2.5 text-center align-middle",
          # Below md: a narrow column, the bar level with the metric's name line.
          "max-md:px-1 max-md:pt-4 max-md:align-top",
          @edge? && "max-md:pr-3",
          @dim? && "opacity-40"
        ]
      }
    >
      <.access_glyph access={@access} label={@label} dates={@dates} today={@today} delta={@delta} />
    </td>
    """
  end

  attr :labels, :list, required: true, doc: "`SanbaseWeb.MetricsAccessDiff.labels/2`"
  attr :class, :any, default: nil

  defp change_chips(assigns) do
    ~H"""
    <div class={["flex flex-wrap gap-1", @class]}>
      <span
        :for={{tone, text} <- @labels}
        data-tone={tone}
        class={[
          "whitespace-nowrap rounded-md px-2 py-0.5 text-xs font-semibold",
          change_class(tone)
        ]}
      >
        {text}
      </span>
    </div>
    """
  end

  defp change_class(:new), do: "bg-success text-success-content"

  defp change_class(:gain),
    do:
      "bg-success/15 text-[color-mix(in_oklab,var(--color-success)_75%,var(--color-base-content))]"

  defp change_class(:loss),
    do: "bg-error/10 text-[color-mix(in_oklab,var(--color-error)_80%,var(--color-base-content))]"

  defp change_class(:same), do: "bg-base-200 font-medium text-base-content/60"

  ## Helpers

  # "Via API" => "via API"
  defp lowercase_first(<<first::utf8, rest::binary>>),
    do: String.downcase(<<first::utf8>>) <> rest

  defp includes(nil), do: nil

  defp includes(plan_key) do
    "Includes " <> Enum.find_value(PlanMetricAccess.plans(), &(&1.key == plan_key && &1.label))
  end

  defp locked?({:locked, _}), do: true
  defp locked?(_), do: false

  @doc "1234567 => \"1,234,567\""
  def delimit(n) when is_integer(n), do: MetricsAccessFormat.delimit(n)
end
