# Tandem Steplight — 60-Second Quickstart & Guide

**Tandem Steplight** lights up the next button on any Chrome tab or macOS app with a click-through **Target Ring** and a draggable floating **Step Card** — with zero focus steal, no vendor SDK, and no browser extension. Your hand stays on the mouse while you learn by clicking.

---

## 60-Second Quickstart

### 1. Install Tandem (Apple Silicon, macOS 14+)

```bash
curl -fsSL https://raw.githubusercontent.com/jsharpe-8020/tandem/main/scripts/download_install.sh | sh
```

Or build from source:

```bash
git clone https://github.com/jsharpe-8020/tandem && cd tandem && make install
```

### 2. Enable two Mac settings

1. **Accessibility** — allow your host app (Terminal, Antigravity, Cursor, VS Code, or Claude) in **System Settings → Privacy & Security → Accessibility**.
2. **Chrome JavaScript bridge** — in Google Chrome, enable **View → Developer → Allow JavaScript from Apple Events**.

Verify both in one command:

```bash
tandem --cli doctor
```

### 3A. Use it with your AI agent

Once Tandem is configured as an MCP server (see the [README setup](../README.md#60-second-setup-works-with-every-mcp-client)), talk to your AI normally — tell it what you want to learn and to guide you with Tandem Steplight instead of clicking for you:

- **Learn one specific workflow:**
  > *"I have Stripe open in Chrome. Walk me through creating a webhook using Tandem Steplight. Don't click anything for me — light up each button and explain what it does."*
- **Explore a brand-new platform (read-only tour):**
  > *"I've never used UiPath Test Manager. Use Tandem Steplight to give me a 5-step read-only tour of the main workspace in my open Chrome tab so I learn where Requirements, Test Cases, and Executions live."*
- **Live production account (safety stop before committing):**
  > *"Guide me through setting up a new IAM role in AWS using Tandem Steplight. Keep my hand on the mouse, explain each field in one sentence, and add a warning stop before the final Create button so nothing goes live until I check it."*

Your AI agent inspects the open tab, calls `cu_guide` with a short step list, rings button #1, and advances each step to green as you click through it.

### 3B. Or run a guided tour from Terminal

Save a `steps.json` file:

```json
{
  "steps": [
    {
      "id": "open-settings",
      "title": "Open Settings",
      "instruction": "Click Settings in the left sidebar.",
      "url_contains": "example.com",
      "selector": "a[href*=\"/settings\"]",
      "target_text": "Settings",
      "receipt": ["Read-only step", "You keep the mouse"],
      "expect": { "url_contains": "/settings" }
    },
    {
      "id": "review-stop",
      "title": "Confirm before saving",
      "instruction": "Review the screen, then click Done on this card to finish.",
      "url_contains": "/settings",
      "target_text": "Save",
      "receipt": ["Guided pause", "No live change made"],
      "warning": "Confirmation stop — click Done ✓ when ready."
    }
  ]
}
```

Then launch the tour:

```bash
tandem --cli steplight --spec steps.json
```

Optional flag: `--timeout-ms <ms>` (default `1200000` ms / 20 minutes; alias: `guide`).

---

## Step JSON Schema Reference

Each spec file is a JSON object with a `steps` array (**max 25 steps** per session).

| Field | Required | Scope | Description |
|---|---:|---|---|
| `title` | **Yes** | All | Short step heading shown on the Step Card. |
| `instruction` | **Yes** | All | One plain sentence telling the user what to click or check. |
| `id` | No | All | Stable step identifier (defaults to `step-1`, `step-2`, …). |
| `tab_id` | No | Chrome | Persistent Chrome tab ID from `cu_chrome(action: "tabs")`. |
| `url_contains` | No | Chrome | Matches the target Chrome tab by URL substring. |
| `selector` | No | Chrome | CSS selector for the element to ring. |
| `target_text` | No | Chrome | Visible text fallback for targeting buttons or links. |
| `target_label` | No | Chrome | `aria-label` or accessible label fallback. |
| `app` | No | macOS | App name for native macOS app targeting. |
| `bundle_id` | No | macOS | Bundle ID (e.g., `com.apple.finder`). |
| `window_id` | No | macOS | Target `CGWindowID`. |
| `ax_label` | No | macOS | Accessibility label to ring inside a native Mac app. |
| `receipt` | No | All | Up to 6 short status badge strings rendered on the Step Card. |
| `warning` | No | All | Amber pre-commit stop callout (pauses before sensitive actions). |
| `expect` | No | All | Self-advancing completion rule (see below). |

### Self-Advancing `expect` Predicates

As soon as your click satisfies the step's `expect` check, the step ticks green and Steplight moves forward:

- `url_leaves` — advances when the tab navigates away from a URL substring.
- `url_contains` — advances when the tab URL includes the given substring.
- `text_contains` — advances when the given text appears on screen.
- `selector_absent` — advances when a CSS selector disappears (e.g., modal closes).
- `dom_changed` — advances when the page DOM changes after the click.

---

## Privacy on Login & Billing Tabs

On sensitive billing, deposit, password, 2FA, or OAuth tabs, Steplight enters **restricted mode**:

- **Zero JavaScript injected** into the page.
- Anchors the Step Card cleanly to the window with a **`Private · no JS`** badge.
- Advances strictly via safe URL checks (`url_leaves` / `url_contains`) or when you click **Done ✓**.

---

## Evergreen Tutorials: Re-Recording When a Platform Updates

Instead of manually re-shooting Loom videos and updating screenshots every time a SaaS platform moves a button, treat each tutorial as a versioned `steps.json` file in git:

1. **Author once with semantic targets.** Prefer `target_text`, `target_label`, `aria-label`, `data-cy`, and `expect` predicates over brittle pixel coordinates or generated CSS class names.
2. **Schedule a sandbox drift check.** Run a weekly/monthly job (or trigger after vendor release notes) against a dedicated sandbox or read-only tenant. Check that each step's target still resolves cleanly and every `expect` check advances.
3. **Auto re-record layout moves.** When a platform restyles a page or shifts a button's position while keeping its label/semantics, Steplight re-targets the live element automatically. Re-run the recording script over the same `steps.json` to emit a fresh 1080p MP4 clip and updated step screenshots from one source of truth.
4. **Self-heal real UI renames via small PRs.** When a vendor renames a menu item or splits a screen, the scheduled check fails on the exact broken step with a DOM snapshot diff. Have your AI agent propose a targeted PR updating that step in `steps.json`, verify on sandbox, and re-render the video and help docs — keeping any write or billing steps gated behind amber `warning` stops.
