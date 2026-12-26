# Introduction

Fundamentally Seal Harness is quite simple. It gives you straightforward tools
for working with the fundamental data structures that define a harness.

## The data structures

- **Secrets** — stored in an encrypted vault
- **Providers** — connections and API keys, which are stored in the secrets
  vault
- **Channels** — connections to various chat channels that let you interact
  with Seal Harness from mobile devices and other settings (things like Signal
  and Telegram)
- **Machines** — servers that are available for your LLMs to run things on
- **Repositories** — repos, which let you track changes to your project over
  time
- **Sessions** — one LLM and one conversation thread, limited by the size of
  the context window
- **Active Tabs** — the sessions you are currently working with

Seal provides a comprehensive REST API for working with this data, as well as a
web frontend built on top of it that provides a nice way to track and work on
multiple projects concurrently.

## Secrets

Secrets live in an [age](https://age-encryption.org)-encrypted **vault**, never
in a plaintext config file and never in an environment variable. Every other
part of Seal refers to a secret by its **name**, and the name is all you can
see: a stored value is write-only, in the UI and in the API alike.

You create the vault during first-run setup, and you choose what unlocks it: a
**local key** Seal makes on this machine, a **YubiKey** you touch, or an **age
key** you already manage yourself.

## Providers

A **provider** is the connection to a model — Anthropic, OpenAI, OpenRouter,
Ollama, Ollama Cloud, or a self-hosted OpenAI-compatible endpoint — plus the
credential that reaches it. The API key is stored in the vault under a
name derived from the provider, so adding a provider is the act that puts a
key in the secrets vault; the config records only which name to look up.

## Channels

A **channel** connects Seal to a chat service, so you can drive the same agents
from your phone that you drive from the web UI. Two kinds exist today:
**Signal** and **Telegram**.

Because a channel is a view onto the same transcript as the browser, a
conversation you start on your phone is the conversation you continue at your
desk. A channel is also a route to an agent that can run commands, so each one
carries an explicit answer to **who may write**.

## Machines

A **machine** is a computer Seal reaches over SSH to run a session's commands
and read its files there, away from the machine Seal itself runs on. The
machine Seal runs on is always available as `local` unless local execution is
turned off.

## Repositories

A **repository** is a git repo you have registered with Seal, together with the
credential that reaches it — a personal access token, a deploy key scoped to
that one repo, or a bot account. Registering it records the URL and the
credential; a session then clones it into its own working directory, so two
sessions on the same repo never fight over a checkout.

## Sessions

A **session** is one model and one conversation thread. It is the unit you
send a message to, and the unit whose working directory holds the files.

A session is bounded by the model's context window. When a conversation
approaches that limit, Seal **compacts** the older history into a checkpoint —
the recent messages stay verbatim — and records the checkpoint in the
transcript, so the session can keep going.

## Active Tabs

**Active Tabs** are the sessions you are currently working with. In the sidebar
that is the **Active tabs** group at the top: the tabs you have open, plus any
session that is waiting on you, working, or has failed. Below it sit **On
hold**, then **Recent**, then **Archived**.

A tab is a persistent, first-class reference to a session (or to a running
harness) rather than a terminal pane, so several channels can point at the same
session at once, and nothing is lost when a window closes.

## One API, many surfaces

The web frontend is one client of the gateway, not the only one. `seal serve`
exposes the whole surface over a single HTTP and WebSocket listener —
`localhost:8080` by default — and every structure above is a JSON route:
`sessions`, `tabs`, `lists`, `secrets`, `providers`, `channels`, `machines`,
`repos`. The browser frontend and the Signal and Telegram channels are peers on
that API, which is why they see the same transcript: they drive the same turns.

The machine-readable specification is published as
[API documentation](../api/index.html).

## Where to go next

- **[Getting started](getting-started.md)** — install Seal, run the gateway,
  and get to your first session.
- **[Sessions and working directories](sessions-and-workdirs.md)** — one fresh,
  isolated working directory per session, and why branching starts empty.
