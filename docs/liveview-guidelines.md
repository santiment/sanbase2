# LiveView, HEEx and frontend guidelines

Read this before editing LiveViews, components, templates, CSS or JS. General project rules are in
[AGENTS.md](../AGENTS.md).

## This project

- `use SanbaseWeb, :live_view` already applies the `SanbaseWeb.Layouts` `:app` layout. **Don't** wrap templates in `<Layouts.app>`: it raises, because the layout template expects `@inner_content`, not a slot.
- `Layouts`, `JS`, `~p` and the core components are already imported or aliased through `html_helpers` in `lib/sanbase_web.ex`.
- Admin LiveViews belong in a `live_session` in `lib/sanbase_web/router.ex` using `@admin_panel_on_mount` (read-only or mixed), `@admin_panel_editor_on_mount` (write-only forms) or `@admin_panel_owner_on_mount` (privilege changes). Pages that mix reading and writing stay on `@admin_panel_on_mount` and must add `on_mount {SanbaseWeb.AdminEditPermission, {:write_events, [...]}}` in the LiveView so Viewers cannot trigger writes.
- Use `<.icon name="hero-x-mark" class="w-5 h-5"/>` for icons, never `Heroicons` modules.
- Use the imported `<.input>` for standard form inputs. It ignores a custom `class` (the attribute is rendered twice and browsers keep the default one); style the wrapper with `outer_div_class`. For compact inline controls that need classes like `input-sm` or `select-sm`, use a plain `<input>` / `<select>` with daisyUI classes.
- Don't call `<.flash_group>` outside the layout templates in `lib/sanbase_web/components/layouts/`.

### CSS and JS

- The admin UI uses Tailwind v4 and daisyUI (`btn`, `badge`, `card`, `table`, `join`, ...). Reuse those classes and the theme colors from `assets/css/app.css` so that pages look consistent.
- Tailwind v4 needs no `tailwind.config.js`. Keep the import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../js";
      @source "../../lib/sanbase_web.ex";
      @source "../../lib/sanbase_web";

- **Never** use `@apply` in raw CSS.
- Import vendored JS and CSS into `app.js` and `app.css`; don't reference them from layouts.
- Alpine.js is loaded in `app.js` and holds small client-only state in a few places, such as the admin sidebar, the popover and the admin components. Reuse those components as they are. For new behavior prefer `JS` commands and hooks.
- If the local admin panel has no styles, run `bin/build_assets.sh` and restart the server.

### Design

- Admin pages are working tools: favor clear labels, units, readable tables and visible loading, empty and error states over decoration.
- Opening a form and saving it must not change data. Show an unset value as unset, not as the first option.
- Bulk actions show how many rows they affect and ask for confirmation.
- Look at the rendered page before calling UI work done.

## HEEx

- Give forms, buttons and other key elements a unique, stable DOM id, so tests can use it: `<.form for={@form} id="product-form">`
- Use `{...}` in tag attributes and for values in tag bodies. Use `<%= ... %>` only for block constructs (`if`, `cond`, `case`, `for`) in tag bodies.
- Prefer the `:if` and `:for` attributes over `<%= if ... %>` and `<%= for ... %>`.
- Split large views into small, named function components with declared attributes.
- Prefer `<%= cond do %>` over nested `if` blocks. There is no `else if`.
- Use a list for multiple or conditional classes: `class={["px-2", @active && "font-bold"]}`
- To show literal `{` or `}` in a `<pre>` or `<code>` block, add `phx-no-curly-interpolation` to the tag. Inside it, interpolate with `<%= ... %>`.
- Comments are `<%!-- comment --%>`.
- Put app-wide template imports and aliases in `html_helpers` in `lib/sanbase_web.ex`.

## LiveView

- Navigate with `<.link navigate={...}>`, `<.link patch={...}>`, `push_navigate` and `push_patch`.
- Name LiveViews with a `Live` suffix. Avoid LiveComponents unless there is a strong, specific need.

### Forms

- Build the form with `to_form/2` in the LiveView, from a changeset or from params:

      assign(socket, form: to_form(changeset))
      assign(socket, form: to_form(params, as: :user))

- In the template use `<.form for={@form} id="user-form" phx-change="validate" phx-submit="save">` and `<.input field={@form[:name]} />`.
- Don't use `<.form let={f}>` and don't access a changeset in a template. Some older forms still use `let`.

### Streams

Use streams for collections that are large or grow. Small, bounded lists can stay plain assigns.

- Append: `stream_insert(socket, :messages, new_msg)` (or `stream(socket, :messages, new_msgs)` for a list)
- Prepend: `stream_insert(socket, :messages, new_msg, at: 0)`
- Replace, for example after filtering: `stream(socket, :messages, messages, reset: true)`
- Delete: `stream_delete(socket, :messages, msg)`

The parent needs `phx-update="stream"` and a DOM id, and every child (including any non-stream empty-state element) needs a unique DOM id:

      <div id="messages" phx-update="stream">
        <div id="messages-empty" class="hidden only:block">No messages yet</div>
        <div :for={{id, msg} <- @streams.messages} id={id}>{msg.text}</div>
      </div>

- Streams can't be enumerated, counted or filtered. To filter, load the data again and reset the stream. Keep a count in its own assign.
- The empty state above works only if it has its own DOM id and is the only other element next to the `:for` (without an id, LiveView duplicates it on patches).
- If another assign changes what a streamed item shows, insert that item again with `stream_insert/3` in the same update.

### JavaScript hooks

- Put hooks in `assets/js/hooks/` and add them to the `Hooks` object in `assets/js/app.js`.
- **Colocated hooks don't work in this project yet.** Phoenix's own guidelines recommend them, but they need the `:phoenix_live_view` compiler in `mix.exs`, the build path in esbuild's `NODE_PATH` and an import in `app.js`, and none of these is set up. Don't write inline `<script>` tags in LiveView templates either. The two in the root and admin layouts are deliberate: they must run before the first paint.
- An element with `phx-hook` needs a unique DOM id. If the hook manages its own DOM, also set `phx-update="ignore"`.
- Server to hook: `push_event(socket, "my_event", %{...})`, received with `this.handleEvent("my_event", ...)`. Return the updated socket.
- Hook to server: `this.pushEvent("my_event", {...}, reply => ...)`, answered with `{:reply, %{...}, socket}`.

### Tests

- Use `Phoenix.LiveViewTest`. Select by DOM id with `element/2` and `has_element?/2`, not by matching raw HTML or text.
- Drive forms with `render_change/2` and `render_submit/2`.
- To wait until the LiveView has handled its messages, call `render(view)` instead of sleeping.
- Test outcomes, not implementation details. Split large cases into small, isolated files.
- When a selector fails, print only the relevant HTML:

      render(view) |> LazyHTML.from_fragment() |> LazyHTML.query("#my-form") |> IO.inspect()

---

Based on Phoenix's [usage rules](https://github.com/phoenixframework/phoenix/tree/main/usage-rules) as of 2026-12-29, adapted to this project.
