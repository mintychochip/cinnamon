# Watch browser activity (/while-it-drives-a-browser)

<a id="while-it-drives-a-browser" className="command-anchor" />

When an agent uses [`m.browser`](./browser-and-terminal.mdx#browser-and-terminal), two rows above the composer report what it is doing and where:

```text
  ◉ Browser  clicking "Sign in"                       4s
    localhost:3000/login · My Shop
```

## Status indicators [#status-indicators]

- **Blinking `◉`:** a call is active — cyan while reading, waiting, or taking a screenshot; orange while acting (opening, clicking, typing, pressing keys, or running JavaScript).
- **Dimmed rows:** the call finished and the agent still holds the tab while thinking between calls.
- **Red `✗`:** the call failed, showing what went wrong and why.
- **`(subagent)`:** marks calls made by a subagent.
- **Queued count:** parallel browser calls run sequentially; the first is shown and the rest are counted as queued.
- **Short terminals:** the display collapses to a single row.

When the turn ends, one summary line stays in the transcript, such as `✓ Browser localhost:3000/cart · 5 steps · tab still connected`. "Still connected" means the agent can reuse the tab next turn; click Sairen's toolbar button on that tab to take control back.

## Privacy [#privacy]

Status rows show field names, button labels, and page titles, but never show text typed into fields, executed JavaScript, or a URL's login, query string, or fragment.