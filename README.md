# free-agent

**free-agent** is a Ruby port of the [Microsoft FreeHand](https://github.com/microsoft/FreeHand) agent core and CLI. Give it a task and it can run Bash commands, work with files, consult another model, or pause to ask you a question. Sessions persist across runs. Use it interactively in a terminal, pipe input from another command, or embed the same executable in an application that exchanges JSON events with the agent.

Bash can run directly in your project directory or in a persistent Docker sandbox. The sandbox lets an application keep a workspace across turns while the host handles model credentials and API requests.

## Background & Motivation

Inspired by Microsoft Research's [FreeHand](https://github.com/microsoft/FreeHand), this project explores how far frontier models can go with a minimal agent harness, sandboxed execution, and the freedom to choose their own approach to solving tasks.

I wrote about the design philosophy, architecture, practical experiments, and how to build a fully functional AI chatbot with Ruby on Rails in about 30 minutes:

📝 [How to Build a Powerful AI Chatbot in 30 Minutes with Ruby on Rails](https://medium.com/@yurynovikov/how-to-build-a-powerful-ai-chatbot-in-30-minutes-with-ruby-on-rails-fafdd9ee4d41)

🚀 [Try the live demo](https://chat.pubbup.net/)

## Quick start

Install Ruby with Bundler, Git, and Bash. Then clone the repository and run your first prompt:

```sh
git clone https://github.com/engeen/free-agent.git
cd free-agent
bundle install
bin/free-agent login openai
bin/free-agent -p "Give me a brief tour of this repository"
```

`login` prompts for an API key in the terminal. For the official APIs, you can also set `OPENAI_API_KEY` or `ANTHROPIC_API_KEY`. To work in another project, add this repository’s `bin` directory to your `PATH` and run `free-agent` from that project. On the first interactive run, the CLI asks whether to load the project's instructions and skills.

| Task | Command |
| --- | --- |
| Start a conversation | `bin/free-agent` |
| Pipe in changes for review | `git diff \| bin/free-agent -p -` |
| Continue the latest session in this directory | `bin/free-agent -c` |
| Find and resume a session | `bin/free-agent sessions`, then `bin/free-agent --resume ID` |
| Try a different approach from the same conversation history | `bin/free-agent --resume ID --fork` |
| Inspect connection settings or CLI options | `bin/free-agent status`, `bin/free-agent --help` |

With `-p`, the CLI writes the final answer to stdout and the session ID and action descriptions to stderr. While a task is running in a terminal, type a clarification and press Enter to send it. If the agent calls `ask_user`, the session keeps the question so you can answer when you resume.

## Tools

| Tool | What it does |
| --- | --- |
| `bash` | Runs `bash -lc` in the working directory and returns output and exit status. The session retains the full output. You can configure both the timeout and how much output the model receives. |
| `ask_user` | Pauses the task with a question and up to six choices. The user can also give a free-form answer. |
| `ask_model` | Sends a question and selected files to a model in the configured catalog. Profiles support text consultation, image editing, and Decisions. Usage counts toward the current session. |
| `attach_file` | In `programmatic` mode, attaches a file from the workspace root to the reply. Accepts PNG images and UTF-8 CSV, TXT, Markdown, and JSON files up to 20 MiB each. |
| MCP tools | Expose external functions, such as searching a user's document library. An application can supply multiple servers, each with its own description and token. |

## Docker sandbox

With a local Docker engine running, pass the image to use for the session:

```sh
bin/free-agent --docker-image debian:bookworm-slim -p "List the files in the workspace"
```

The first Bash command or configured hook starts the container. Subsequent commands and resumed sessions reuse it. A branch created with `/fork` has its own conversation history and shares the parent’s container and working files.

| Container path | Contents | Access |
| --- | --- | --- |
| `/workspace` | Host working directory where the session started | Read/write |
| `/session` | Original session directory, including its history and command output | Read-only |
| `/session/branches/<id>` | History for an individual branch | Read-only |

The CLI and HTTP requests to model providers run on the host. Container commands run with the user's UID and GID, all Linux capabilities dropped, and a process limit. Writes to `/workspace` immediately affect host files. Docker networking is available by default.

Custom images need Bash, sh, sleep, and GNU timeout. Set `docker_image` in `config.json` to choose a default image. Start a new session to switch images.

## Models and configuration

The CLI reads `~/.free-agent/config.json`. Set `FREE_AGENT_HOME` to choose a different directory for configuration and sessions. The primary model drives the conversation and can consult profiles in `model_catalog` through `ask_model`. For example, with credentials for both providers, this configuration lets an OpenAI model ask an Anthropic model for a review:

```json
{
  "provider": "openai-responses",
  "model": "gpt-6.1-sol",
  "model_catalog": {
    "reviewer": {
      "label": "Reviewer",
      "provider": "anthropic",
      "model": "claude-opus-5-5"
    }
  }
}
```

Use model IDs available to your accounts. The CLI implements OpenAI Responses, OpenAI Chat Completions, and Anthropic Messages, with connection presets for Azure, Bedrock, and Vertex. For a compatible gateway, set `--provider`, `--api-base`, and `--api-key-env`. A host application can pass multiple sets of credentials through `FREE_AGENT_CONNECTIONS` and select one per profile using its `connection` field.

Select the primary model with `--model ID` at launch or `/model ID` in the interactive terminal. To replace the system prompt, set `system_prompt` in the configuration or pass `--system-prompt TEXT`. Passing `--system-prompt ''` restores the built-in prompt.

## File inputs and outputs

To send attachments, run the CLI with `--prompt-json -p -` and write a JSON object to stdin. Supply the prompt in `text`, images as data URLs in the `images` array, and documents in the `files` array. Each document has a `filename` and a `file_data` field containing a Base64 data URL. A request accepts up to five attachments in total. Supported input types are PNG, JPEG, WebP, GIF, PDF, TXT, Markdown, CSV, and JSON. Individual model APIs determine which formats they can read.

`ask_model` accepts attachment references such as `attachment:1` and filenames from the workspace. An `image_edit` profile takes source images and returns a PNG. Subsequent edits can use the last edited image. A `decisions` profile can choose between options, score against an ordered scale, or evaluate a condition. For a text consultation, the calling model may pass a `tools` array containing `bash`, `attach_file`, or named MCP tools available in the session. An omitted or empty array requests a text-only consultation. The consultation shares the session workspace, Bash policy and budget, and returns its result to the caller. The main agent handles further delegation and user questions. For text consultations, set `output_filename` to receive the result as a file.

To deliver a file produced by Bash, the agent calls `attach_file`. The CLI saves a copy in the session's `artifacts/` directory and emits an `artifact` event with the filename, MIME type, and Base64 data. The host application uses that event to attach the file to the reply.

## Embedding and MCP

```sh
bin/free-agent --context-mode programmatic --json -p "Draft a work plan"
```

The CLI writes one JSON event per line to stdout. Save the ID from `session`, display streaming text from `delta`, and read the final answer from `result`. In `programmatic` mode, the CLI omits the repository path, host OS, and local project instructions from the initial context.

For two-way interaction, use `--control-stdio --json -p -`. Send the initial prompt as a JSON line. At each `input_checkpoint`, reply with `{"updates":[]}` or include queued clarifications as objects with `id` and `text` fields in the `updates` array. On `awaiting_user`, save the question's `call_id`. To deliver the user's answer on the next run, pass `--resume ID --answer-call CALL_ID -p "The user's answer"`.

For session-scoped MCP tools, the host passes a JSON object in `FREE_AGENT_MCP`. Each server has its own Bearer token. Its `description` tells the model when to use the tools it discovers there.

```json
{
  "Knowledge": {
    "endpoint": "https://chat.example.org/mcp",
    "bearer_token": "<current-user-token>",
    "description": "Search the user's personal library for information relevant to the request."
  }
}
```

If this server advertises `search_documents`, the model sees `Knowledge__search_documents`. Use HTTPS for remote servers. HTTP on loopback is supported for development. You can also manage locally configured stdio or HTTP servers using `bin/free-agent mcp` with the `add`, `list`, `tools`, and `call` subcommands.

## Sessions, context, and diagnostics

- **History.** A root session stores `state.json`, `transcript.json`, and `journal.jsonl` in `$FREE_AGENT_HOME/sessions/<id>/`. Bash output goes in `outputs/` and generated attachments in `artifacts/`. Use `/context` to open the transcript in your editor. Context compaction is available for long conversations.
- **Branching and recovery.** Use `/fork` to branch from the current history. With snapshots enabled, `/diff` shows workspace changes and `/undo` restores files from a snapshot. When running locally, the agent can invoke `free-agent restart` through Bash to reload the CLI and continue with the same session ID.
- **Project instructions.** In trusted projects, the agent loads `AGENTS.md` or `CLAUDE.md` and supports skills defined in `SKILL.md` and custom slash commands. Use `/skills` to list available skills.
- **Hooks.** Configure `on_session_start`, `pre_bash`, `post_bash`, and `post_turn` under `hooks` in the configuration file. Each hook reads JSON from stdin. A nonzero exit status from `pre_bash` blocks the command.
- **Usage.** Run `/usage` to inspect token counts and the cumulative cost for models with known rates. Set `max_cost_usd` to configure a session budget. Rates are stored in [pricing.json](lib/free_agent/pricing.json).
- **API audit.** Set `FREE_AGENT_AUDIT_TURN` to a UUID for the turn to write `audit-<uuid>.jsonl` in the session directory. Requests and responses share an attempt ID. Records include the endpoint, request and response data, duration, usage, and tool events.

## Development and license

Run the tests with `bundle exec rake test`. The [original project notes (in Russian)](PROJECT_STATUS.md) cover the porting plan, parity criteria, and implementation history.

The Ruby port and original additions are licensed under the [MIT + No Capture License (MITNC-1.1)](LICENSE). Portions derived from Microsoft FreeHand remain under the [MIT license](LICENSE.FreeHand).
