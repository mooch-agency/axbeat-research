"""Two small Harbor agents. Harbor's own Claude Code agent does the work; this adds what our main test had and Harbor has no option for."""
import shlex, time
from pathlib import Path
from harbor.agents.base import BaseAgent
from harbor.agents.installed.claude_code import ClaudeCode
WORK = "/home/agent/run/work/StakingRewards.sol"
class GasGolfClaude(ClaudeCode):
    def build_cli_flags(self):
        return super().build_cli_flags() + ' --tools Bash,Read,Edit,Write,Grep,Glob --strict-mcp-config'
    def _model_alias_env(self, model, *, all_aliases): return {}   # Harbor names every model role after ours; naming the Fable one makes Claude Code tell Sonnet and Opus they are Claude Fable 5
    async def run(self, instruction, environment, context):
        await self.exec_as_agent(environment, command="echo $(($(date +%s) + 1200)) > /home/agent/run/deadline")   # for the timeleft command
        await super().run(instruction, environment, context)
class Replay(BaseAgent):
    """Hands in a saved contract instead of calling a model, so the Harbor grader can be compared with ours for free."""
    def __init__(self, *a, sol, **k): super().__init__(*a, **k); self.sol = Path(sol)
    @staticmethod
    def name(): return "replay"
    def version(self): return "1"
    async def setup(self, environment): pass
    async def run(self, instruction, environment, context):
        await environment.upload_file(self.sol, WORK)
        context.metadata = {"sol": self.sol.name}
