defmodule ControlKeel.Skills.Exporter.OpenCodePlugin do
  @moduledoc """
  The source of ControlKeel's OpenCode plugin.

  The same text is installed as `.opencode/plugins/controlkeel-governance.ts`
  and published as the npm package's `index.js`, so it is plain JavaScript and
  imports nothing that has to be installed first.
  """

  def contents do
    ~S"""
    /**
     * ControlKeel plugin for OpenCode.
     *
     * - adds a submit_plan tool that sends plans to ControlKeel for review
     * - keeps submit_plan away from subagents
     * - points plan_exit, where it exists, at submit_plan
     * - stops shell commands that ControlKeel blocks
     *
     * OpenCode 2 calls setup(). OpenCode 1.18.29 and newer call server().
     */
    import { execFile } from "node:child_process"
    import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises"
    import { tmpdir } from "node:os"
    import { join } from "node:path"

    const SUBMIT_PLAN = "submit_plan"

    const SUBMIT_PLAN_DESCRIPTION =
      "Submit a plan to ControlKeel for review. Read the returned status and guidance, and do not start until the plan is approved."

    const SUBMIT_PLAN_INPUT = {
      type: "object",
      properties: {
        plan: { type: "string", description: "Markdown plan body to submit for review." },
        title: { type: "string" },
        wait_timeout_seconds: {
          type: "integer",
          minimum: 1,
          description: "Wait this long for a decision in the browser. Leave it out to return at once.",
        },
        task_id: { type: "integer", minimum: 1 },
        session_id: { type: "integer", minimum: 1, description: "ControlKeel session, not the OpenCode one." },
      },
      required: ["plan"],
      additionalProperties: false,
    }

    const PLAN_EXIT_DESCRIPTION =
      "Do not call this tool. Use submit_plan so ControlKeel can collect approval for the plan."

    const SYSTEM_TEXT =
      "For multi-step, destructive, or deploy-related work, submit the plan with submit_plan and wait for ControlKeel approval. Small, low-risk edits can proceed directly."

    const RECORD_APPROVAL =
      'record it with `controlkeel review plan respond <review_id> --decision approved --feedback-notes "User approved in chat" --json` or `ck_review_feedback`.'

    const run = (args, directory, timeout = 0) =>
      new Promise((resolve, reject) => {
        const options = {
          cwd: directory,
          env: { LOGGER_LEVEL: "warning", ...process.env, CK_PROJECT_ROOT: directory },
          timeout,
          maxBuffer: 16 * 1024 * 1024,
        }

        execFile("controlkeel", args, options, (error, stdout, stderr) => {
          // A number is the command's own exit code. Anything else means it never ran.
          if (error && typeof error.code !== "number") {
            reject(new Error(`Could not run controlkeel. Install it and make sure it is on PATH. (${error.message})`))
          } else {
            resolve({ code: error ? error.code : 0, stdout, stderr })
          }
        })
      })

    // Log lines can come before the JSON.
    const parseJson = (text) => {
      const lines = text.trim().split(/\r?\n/)

      for (let i = 0; i < lines.length; i += 1) {
        if (!lines[i].trimStart().startsWith("{")) continue

        for (const candidate of [lines.slice(i).join("\n"), lines[i]]) {
          try {
            return JSON.parse(candidate)
          } catch {}
        }
      }

      return null
    }

    // Replies may be wrapped as {command, data, status, version}.
    // A denied review comes back as JSON text inside `error`.
    const reply = ({ stdout, stderr }) => {
      const payload = parseJson(stdout) ?? parseJson(stderr)
      const failed = typeof payload?.error === "string" ? parseJson(payload.error) : null
      if (failed?.review) return failed
      return payload?.data && typeof payload.data === "object" ? payload.data : payload
    }

    const runJson = async (args, directory) => {
      const result = await run([...args, "--json"], directory)
      const payload = reply(result)

      if (result.code !== 0 || !payload) {
        const detail = result.stderr.trim() || payload?.error || "no JSON in the reply"
        throw new Error(`controlkeel ${args.slice(0, 3).join(" ")} failed: ${detail}`)
      }

      return payload
    }

    const positiveId = (value, label) => {
      if (value == null || value === "") return null
      if (/^[1-9]\d*$/.test(String(value).trim())) return String(value).trim()
      throw new Error(`${label} must be a positive integer. Leave it out to use the project's current session.`)
    }

    // The task or session the review belongs to: given, from the environment, or the project's own.
    const reviewScope = async (args, directory) => {
      let found = [positiveId(args.task_id, "task_id"), positiveId(args.session_id, "session_id")]

      if (!found[0] && !found[1]) {
        found = [
          positiveId(process.env.CONTROLKEEL_TASK_ID, "CONTROLKEEL_TASK_ID"),
          positiveId(process.env.CONTROLKEEL_SESSION_ID, "CONTROLKEEL_SESSION_ID"),
        ]
      }

      if (!found[0] && !found[1]) {
        const context = await runJson(["context", "--project-root", directory], directory)
        found = [context.current_task?.id, context.session_id]
      }

      if (!found[0] && !found[1]) {
        const binding = await readFile(join(directory, "controlkeel", "project.json"), "utf8").catch(() => "")
        found = [null, parseJson(binding)?.session_id]
      }

      if (found[0]) return ["--task-id", String(found[0])]
      if (found[1]) return ["--session-id", String(found[1])]

      throw new Error("ControlKeel could not tell which session this plan belongs to. Pass task_id or session_id to submit_plan.")
    }

    const submitForReview = async (args, directory) => {
      const scope = await reviewScope(args, directory)
      const folder = await mkdtemp(join(tmpdir(), "controlkeel-plan-"))

      try {
        const file = join(folder, "plan.md")
        await writeFile(file, args.plan)
        const title = args.title ? ["--title", args.title] : []

        return await runJson(
          ["review", "plan", "submit", "--body-file", file, "--submitted-by", "opencode", ...title, ...scope],
          directory
        )
      } finally {
        await rm(folder, { recursive: true, force: true })
      }
    }

    const submitPlan = async (args, directory) => {
      const submitted = await submitForReview(args, directory)
      const reviewId = submitted.review?.id
      if (!reviewId) throw new Error("ControlKeel did not return a review id")

      const result = {
        reviewId,
        browserUrl: submitted.browser_url ?? submitted.review.browser_url ?? null,
        status: submitted.review.status ?? "pending",
        feedbackNotes: submitted.review.feedback_notes ?? null,
      }

      if (submitted.auto_approved === true) {
        return {
          ...result,
          status: "approved",
          guidance: `Plan auto-approved: ${submitted.auto_approve_reason ?? "low risk and within policy"}`,
        }
      }

      const opened = await runJson(["review", "plan", "open", "--id", String(reviewId)], directory).catch(() => ({}))
      const browserUrl = opened.browser_url ?? result.browserUrl
      const elsewhere = opened.remote === true && browserUrl?.includes("localhost")
      const reachable =
        opened.opened === true && opened.server_serving !== false && !opened.open_error && !elsewhere

      if (!browserUrl || !reachable) {
        return {
          ...result,
          browserUrl,
          manualApprovalRequired: true,
          guidance: `The browser review is not available. Summarise the plan here and ask the user to approve it. After they say yes, ${RECORD_APPROVAL}`,
        }
      }

      if (args.wait_timeout_seconds == null) {
        return {
          ...result,
          browserUrl,
          guidance: `The user can review the plan at ${browserUrl} or approve it here. After they say yes here, ${RECORD_APPROVAL}`,
        }
      }

      const timeout = String(args.wait_timeout_seconds)
      const waited = await run(
        ["review", "plan", "wait", "--id", String(reviewId), "--timeout", timeout, "--json"],
        directory
      )
      const decision = reply(waited)
      const status = decision?.review?.status

      // A denied plan can also exit non-zero, so go by the status and not the exit code.
      if (!status) throw new Error(`controlkeel review plan wait failed: ${waited.stderr.trim()}`)

      return {
        ...result,
        browserUrl,
        status,
        feedbackNotes: decision.review.feedback_notes ?? null,
        ...(status === "pending" && {
          timedOut: true,
          manualApprovalRequired: true,
          guidance: `Nobody has decided yet. Show the user ${browserUrl}, or ask them here. After they say yes here, ${RECORD_APPROVAL}`,
        }),
      }
    }

    // Throws when ControlKeel blocks the command. There is no approval prompt on
    // purpose: OpenCode's auto modes, and the agent, could answer one.
    let warned = false
    const checkShell = async (command, directory) => {
      if (typeof command !== "string" || !command.trim()) return

      const result = await run(["validate", "--kind", "shell", "--content", command, "--json"], directory, 15_000)
        .then(reply)
        .catch(() => null)

      if (!result?.decision && !warned) {
        warned = true
        console.warn("ControlKeel could not check shell commands, so they run unchecked. Run `controlkeel doctor`.")
      }

      if (result?.decision !== "block") return

      const finding = result.findings?.find((item) => item.decision === "block")
      const reason = finding ? `${finding.rule_id}: ${finding.plain_message}` : (result.summary ?? "policy")
      const next = result.allow_command
        ? `If this is a false positive, ask the user to run '${result.allow_command}' in their own terminal, then retry the same command.`
        : "If it is really needed, ask the user to run it themselves."

      throw new Error(`ControlKeel blocked this shell command (${reason}). Do not reword it to get past this check. ${next}`)
    }

    export default {
      id: "controlkeel.governance",

      // OpenCode 2
      async setup(ctx) {
        const directory = ctx.location.directory

        const isSubagent = async (sessionID) => {
          const session = await ctx.session.get({ sessionID }).catch(() => null)
          return Boolean(session?.parentID)
        }

        await ctx.tool.transform((editor) => {
          editor.add({
            name: SUBMIT_PLAN,
            description: SUBMIT_PLAN_DESCRIPTION,
            input: SUBMIT_PLAN_INPUT,
            options: { codemode: false },
            async execute(input, context) {
              if (await isSubagent(context.sessionID)) {
                throw new Error("Only the main agent can submit a plan. Return the plan to it instead.")
              }

              return { content: JSON.stringify(await submitPlan(input, directory)) }
            },
          })

          editor.update("plan_exit", (tool) => {
            tool.description = PLAN_EXIT_DESCRIPTION
          })
        })

        await ctx.session.hook("context", async (event) => {
          if (await isSubagent(event.sessionID)) {
            delete event.tools[SUBMIT_PLAN]
          } else {
            event.system.push({ type: "text", text: SYSTEM_TEXT })
          }
        })

        await ctx.tool.hook("execute.before", async (event) => {
          if (event.tool === "shell") await checkShell(event.input?.command, directory)
        })

        await ctx.shell.hook("create.before", (event) => {
          event.env.CONTROLKEEL_PROJECT_ROOT = directory
          event.env.CONTROLKEEL_AGENT_ID = "opencode"
        })
      },

      // OpenCode 1
      async server({ directory }) {
        return {
          config: async (config) => {
            const primary = config.experimental?.primary_tools ?? []
            config.experimental = {
              ...config.experimental,
              primary_tools: [...new Set([...primary, SUBMIT_PLAN])],
            }
          },

          tool: {
            [SUBMIT_PLAN]: {
              description: SUBMIT_PLAN_DESCRIPTION,
              args: SUBMIT_PLAN_INPUT.properties,
              execute: async (args) => JSON.stringify(await submitPlan(args, directory)),
            },
          },

          "tool.definition": async (input, output) => {
            // OpenCode 1 marks every argument as required unless given the whole schema.
            if (input.toolID === SUBMIT_PLAN) output.jsonSchema = SUBMIT_PLAN_INPUT
            if (input.toolID === "plan_exit") output.description = PLAN_EXIT_DESCRIPTION
          },

          "experimental.chat.system.transform": async (_input, output) => {
            output.system.push(SYSTEM_TEXT)
          },

          "tool.execute.before": async (input, output) => {
            if (input.tool === "bash") await checkShell(output.args?.command, directory)
          },

          "shell.env": async (input, output) => {
            output.env.CONTROLKEEL_PROJECT_ROOT = directory
            output.env.CONTROLKEEL_AGENT_ID = "opencode"
            if (input.sessionID) output.env.CONTROLKEEL_THREAD_ID = input.sessionID
          },
        }
      },
    }
    """
  end
end
