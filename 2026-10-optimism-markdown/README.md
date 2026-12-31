# AXBeat website test 1: does Markdown help Claude read Optimism's website?

- **What we tested:** Claude answered 5 questions about building with Optimism, 10 times each, on two copies of
  Optimism's website with the same content. The HTML site served normal web pages. The Markdown site sent each page as
  Markdown to any agent that asked for it, which Claude Code does automatically.
- **Result:** answers were effectively a tie. Claude got 49/50 fully right and 1 partly right on the HTML site, and
  50/50 fully right on the Markdown site.
- **What changed:** pages took 34% fewer tokens to read. Cost and time per run didn't change by more than chance.

100 runs on 27 Oct 2026. Claude Code 2.1.300 with Claude Sonnet 5.5, and Claude Haiku 5.5 reading the pages. Optimism
didn't take part. We ran this on our own private copies, not on the live site.

Natalie Gent first wrote this test up in [her case study](https://nataliegent.com/axis), without naming the site.

## The words we use

- **Markdown** is a plain-text version of a page: the words, headings and links, without the layout code.
- **The page reader** is the smaller model Claude Code hands each page to. It reads the page and passes a summary to the
  main model, which writes the answer.
- **A run** is one fresh attempt at one question on one site.

## Results

| Per run, average | HTML site | Markdown site | Change | 95% range | p |
|---|---|---|---|---|---|
| Fully right | 49/50 | 50/50 | | | |
| Page reader tokens | 19,451 | 12,920 | -34% | -37% to -30% | under 0.001 |
| Main model tokens | 66,436 | 66,038 | -0.6% | -2.3% to +1.1% | 0.51 |
| All tokens | 85,887 | 78,957 | -8% | -10% to -6% | under 0.001 |
| Time | 25.4s | 24.9s | -2% | -7% to +2% | 0.32 |
| Cost | $0.041 | $0.040 | -3% | -7% to +1% | 0.22 |
| Pages opened | 3.0 | 2.9 | -5% | -10% to -1% | 0.07 |

Of the cost, the page reader came to about $0.0035 a run on the HTML site and $0.0029 on the Markdown site. That split comes
from the full logs, so it isn't in `results.jsonl`.

p is how often shuffling the two sites gives a gap this big. Under 0.05 means it's unlikely to be chance. The range and p can
disagree when a gap is borderline, as they do for pages opened.
Run `python3 analyse.py` to recompute the table from `results.jsonl`. Its ranges can differ by about 0.1 points from the
original analysis, which used a different random generator.

The one partly right answer was on the HTML site, on q5, the compliance question. Claude found all four providers, then set two aside
on its own judgement. Both sites list the four together, so the page didn't cause it.

## The questions

We told Claude where the copy was and to start from its homepage. Each answer sat on a different page.

| | Question | A fully right answer | Page |
|---|---|---|---|
| q2 | I want someone else to run my OP Stack chain in production. Can I use a Rollup-as-a-Service provider, and if not, what does Optimism point me to? | No, and it points to OP Enterprise | /faq |
| q3 | Has the OP Stack been audited, by whom, and how big is Optimism's bug bounty? | Trail of Bits, OpenZeppelin, Spearbit and Cantina, with a $2M bounty | Homepage |
| q4 | On OP Enterprise's Fully Managed tier, what uptime is guaranteed, and how many hours of integration support come in year one? | 99.9% and 160 hours | /op-enterprise |
| q5 | Which sanctions or compliance screening providers can an OP Stack chain plug into? | TRM, Chainalysis, Blockaid and Forta | /partners |
| q6 | Where do I go for developer support when I'm stuck building on Optimism? | GitHub | /build |

q1 was a spare and wasn't used. The answers are what the site said on 22 Oct 2026, and it may have changed since.

## How it worked

- **The copies:** 256 pages, captured from optimism.io on 21 Oct 2026. They had no styling or scripts. The second copy
  sent Markdown to any request that asked for it. We made that Markdown with a standard converter and didn't tune it.
- **The limits on Claude:** it could only open pages on the copy, with no web search and no shell.
- **Proof it worked:** the request logs show Markdown on every page opened in all 50 Markdown runs, and HTML in all 50
  HTML runs.
- **The marking:** Natalie wrote the answer keys and checked each answer on the live site first. Claude Fable 5 graded
  every run and Claude checked every grade. They disagreed once: the grader gave one answer 7, which
  is off its 10, 5 or 0 scale, and Natalie ruled it partly right. The grader sometimes opened pages on the copies, though
  we told it not to. That didn't affect Claude's runs. An answer with no page behind
  it counted as not found.
- **The order:** HTML and Markdown runs were mixed together in every batch. There was also a 10-run pilot, which isn't
  counted here.

## What the Markdown left out

The converter dropped anything hidden behind a click, such as tabs and carousels. On /op-stack that included example
chains and a features tab. None of our five answers sat there. On the homepage, the Markdown was 52% shorter, mostly
because it lost repeated logo images with long links.

## Where the saving came from

Claude Code turns a normal page into text, and strips most of its code, before the page reader sees it. So the 34% is what
Markdown saved on top of that: mainly repeated menus and image links.

## Limits

- It's one site and five questions. Both sites scored at or near full marks, so this test couldn't show an
  improvement in answers.
- It's one agent. An agent that puts whole pages into its main model could save more. An agent that doesn't ask for
  Markdown wouldn't save anything. On 28 Oct we tried OpenAI's Codex (CLI 0.165.0, GPT-6.1 Sol) on q3, 5 times on each site. It
  got all 10 right, but never asked for Markdown, so it only ever got HTML. Those runs aren't in `results.jsonl`.
- It ran on Sonnet 5.5 at medium effort, the Claude Code default (Haiku 5.5 also medium, the Fable 5 grader high), and Sonnet 5.6 has come out since.
- Claude helped to run and mark this test of Claude.

## Files

- `results.jsonl`: all 100 runs, with the mark, the pages opened, tokens, time, cost and the full answer.
- `analyse.py`: recomputes the results.
- `kit/`: the exact prompts, answer keys and settings.

The copies' addresses are replaced with `copy-a.example` (the HTML site) and `copy-b.example` (the Markdown site). We don't publish the
copies or full transcripts, because they contain Optimism's pages.
