"""The agents. Ours is what every test uses. Plain and Broken exist only for check.py."""
import json, shlex
from pathlib import Path
from harbor.agents.installed.claude_code import ClaudeCode
TOOLS = shlex.quote(json.loads((Path(__file__).resolve().parents[1] / "test.json").read_text())["tools"])

class Ours(ClaudeCode):
    """Harbor's Claude Code agent with one default switched off and a fixed tool list."""
    def build_cli_flags(self): return f"{super().build_cli_flags()} --tools {TOOLS} --strict-mcp-config"
    # Behind a proxy, Harbor names every model role after the model under test. Naming the Fable one makes Claude Code tell Sonnet and Opus they are Claude Fable 5.
    def _model_alias_env(self, model, *, all_aliases): return {}

class Plain(Ours):
    """Claude Code started by hand in the same sandbox, with only the flags in test.json and none of Harbor's settings: the known good request that ours must match."""
    async def run(self, instruction, environment, context):
        o = self.options; model = self.model_name.split("/")[-1]
        await self._upload_config_text(environment, content=instruction, remote_path="/tmp/prompt.txt", filename="prompt.txt")
        keep = ["PATH", "HOME", "TMPDIR", "LANG", "TERM"]
        env = " ".join([*(f'{k}="${k}"' for k in keep), "ANTHROPIC_BASE_URL=http://proxy:8899", "ANTHROPIC_API_KEY=not-the-real-key", "DISABLE_AUTOUPDATER=1",
                        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS=32000", "CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK=1"])
        await self.exec_as_agent(environment, command=f"env -i {env} claude -p --model {model} --effort {o.reasoning_effort} --permission-mode bypassPermissions "
            f"--max-budget-usd {o.max_budget_usd} --tools {TOOLS} --strict-mcp-config --output-format stream-json --verbose < /tmp/prompt.txt")

class Broken(Ours):
    """Harbor's default put back, to prove the check catches it."""
    _model_alias_env = ClaudeCode._model_alias_env
