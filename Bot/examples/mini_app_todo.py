"""Runnable Tao Mini App todo demo for a server-trusted bot.

Set TAO_SERVER, TAO_BOT_TOKEN, and TAO_RECIPIENT_ACCOUNT_ID, then run:
    cd Bot && uv run python examples/mini_app_todo.py

Native clients render the structured `mini_app_action` payload as an explicit
button and provide the sandboxed WebView bridge used by this example.
"""

from __future__ import annotations

import asyncio
import json
import os

from tao_bot.token_client import TaoBotTokenClient

HTML = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Todo</title>
<style>
  :root { color-scheme: light dark; font: 16px system-ui; }
  body { margin: 0; padding: 1.25rem; max-width: 40rem; }
  h1 { margin: 0 0 1rem; font-size: 1.35rem; }
  form { display: flex; gap: .5rem; }
  input { flex: 1; min-width: 0; padding: .7rem; }
  button { padding: .65rem .9rem; }
  ul { list-style: none; padding: 0; }
  li { display: flex; align-items: center; gap: .7rem; padding: .65rem 0; border-bottom: 1px solid #8885; }
  li label { flex: 1; overflow-wrap: anywhere; }
  li.done label { opacity: .55; text-decoration: line-through; }
  #status { min-height: 1.25em; opacity: .7; font-size: .85rem; }
</style>
</head>
<body>
<h1>Things to do</h1>
<form id="add"><input id="task" aria-label="New task" placeholder="Add a task" required maxlength="200"><button>Add</button></form>
<ul id="tasks"></ul><p id="status" role="status"></p>
<script>
(() => {
  const list = document.querySelector('#tasks');
  const form = document.querySelector('#add');
  const input = document.querySelector('#task');
  const status = document.querySelector('#status');
  let state = { tasks: [] };
  let version = 0;
  const render = () => {
    list.replaceChildren(...state.tasks.map(task => {
      const row = document.createElement('li');
      row.className = task.done ? 'done' : '';
      const check = document.createElement('input');
      check.type = 'checkbox'; check.checked = task.done;
      check.setAttribute('aria-label', `Mark ${task.text} ${task.done ? 'active' : 'done'}`);
      check.onchange = () => change(task.id, { done: check.checked });
      const label = document.createElement('label'); label.textContent = task.text;
      row.append(check, label); return row;
    }));
  };
  const persist = async () => {
    try {
      const saved = await window.tao.setState(state, version);
      version = saved.version; state = saved.state; status.textContent = '';
      render();
    } catch (error) {
      status.textContent = `Could not save: ${error.message}`;
      const latest = await window.tao.getState(); state = latest.state; version = latest.version; render();
    }
  };
  const change = async (id, patch) => {
    const task = state.tasks.find(item => item.id === id); if (!task) return;
    Object.assign(task, patch); render(); await persist();
    await window.tao.sendEvent({ type: 'todo.updated', task_id: id, done: task.done });
  };
  form.onsubmit = async event => {
    event.preventDefault(); const text = input.value.trim(); if (!text) return;
    const task = { id: crypto.randomUUID(), text, done: false };
    state.tasks.push(task); input.value = ''; render(); await persist();
    await window.tao.sendEvent({ type: 'todo.created', task_id: task.id, text });
  };
  window.tao.getState().then(saved => {
    state = saved.state || { tasks: [] }; if (!Array.isArray(state.tasks)) state.tasks = [];
    version = saved.version; render();
  }).catch(error => { status.textContent = `Could not load: ${error.message}`; });
})();
</script>
</body>
</html>"""


async def main() -> None:
    base_url = os.environ["TAO_SERVER"]
    token = os.environ["TAO_BOT_TOKEN"]
    recipient = os.environ["TAO_RECIPIENT_ACCOUNT_ID"]
    client = TaoBotTokenClient(base_url, token)
    published = await client.publish_mini_app(recipient, "Todo list", HTML)
    instance_id = published["instance_id"]
    await client.set_mini_app_state(
        instance_id, {"tasks": []}, expected_version=0
    )
    await client.send(
        recipient,
        json.dumps(
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "text": "Your todo list:",
                "attachments": [],
                "thread_root_id": None,
                "mini_app_action": {
                    "type": "mini_app",
                    "title": "Open list",
                    "instance_id": instance_id,
                },
            }
        ).encode(),
    )
    print(f"Published {instance_id}; waiting for UI events (Ctrl+C to stop).")
    while True:
        result = await client.mini_app_events(instance_id)
        events = result.get("events", [])
        if events:
            for event in events:
                print(json.dumps(event, ensure_ascii=False))
            await client.ack_mini_app_events(
                instance_id, [event["event_id"] for event in events]
            )
        await asyncio.sleep(1)


if __name__ == "__main__":
    asyncio.run(main())
