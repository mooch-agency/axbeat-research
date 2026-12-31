# AXBeat website test 1: does Markdown help Claude read Optimism's website?

- **What we tested:** Claude answered 5 questions a builder would ask before building with Optimism, 10 times each, on
  two private copies of Optimism's website. One served normal web pages (the HTML site). The other had the same content
  but sent Markdown to any agent that asked for it (the Markdown site).
- **Result:** Claude could already use Optimism's website. It opened the right page in every run, and got 49/50 answers
  fully right on the HTML site and 50/50 on the Markdown site.
- **What Markdown changed:** pages took 34% fewer tokens to read. The answers, cost and speed stayed about the same.

100 runs on 27 Oct 2026. Claude Code 2.1.300 with Claude Sonnet 5.5, and Claude Haiku 5.5 reading the pages. Optimism
wasn't involved, and we ran this on our own copies, not on the live site.

## Why we chose Optimism

Its website answers real builder questions, where some other L2s leave most of that to their docs. Optimism's docs already
serve Markdown and its website didn't when we last checked, on 21 Dec 2026, so it was a good place to see what
Markdown adds.

## The words we use

- **Markdown** is a page as plain text: the words, headings and links, without the layout code.
- **Tokens** are the pieces of words that models read and you pay for.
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

- **The two scores are a tie.** A gap of one answer is too small to mean anything.
- **The one partly right answer was Claude's slip, not the website's.** On q5, Claude found all four compliance providers
  on Optimism's page, then set two of them aside on its own judgement. The page lists the four together.
- **The saving showed up on all five questions,** from 27% to 43%.

p is how often shuffling the two sites gives a gap this big. Under 0.05 means it's unlikely to be chance. The range and p
can disagree when a gap is borderline, as they do for pages opened. Run `python3 analyse.py` to recompute the table from
`results.jsonl`. Its ranges can differ by about 0.1 points from the original analysis, which used a different random
generator.

## Why 34% less reading didn't make it cheaper

Claude Code turns a normal page into text and strips most of its code before the page reader sees it. So the 34% is what
Markdown saved on top of that: mainly repeated menus and image links.

The page reader is also cheap. It came to about $0.0035 of the $0.041 a run cost on the HTML site, and $0.0029 on the
Markdown site. The main model gets a summary of about the same length either way, so its share barely moved. That split
comes from the full logs, so it isn't in `results.jsonl`.

## The questions

We gave Claude the homepage and one question, and it had to find the right page itself. Each answer sat on a different
page: one on the homepage, and the other four one click away.

| | Question | A fully right answer | Page |
|---|---|---|---|
| q2 | I want someone else to run my OP Stack chain in production. Can I use a Rollup-as-a-Service provider, and if not, what does Optimism point me to? | No, and it points to OP Enterprise | /faq |
| q3 | Has the OP Stack been audited, by whom, and how big is Optimism's bug bounty? | Trail of Bits, OpenZeppelin, Spearbit and Cantina, with a $2M bounty | Homepage |
| q4 | On OP Enterprise's Fully Managed tier, what uptime is guaranteed, and how many hours of integration support come in year one? | 99.9% and 160 hours | /op-enterprise |
| q5 | Which sanctions or compliance screening providers can an OP Stack chain plug into? | TRM, Chainalysis, Blockaid and Forta | /partners |
| q6 | Where do I go for developer support when I'm stuck building on Optimism? | GitHub | /build |

q1 was a spare and wasn't used. The answers are what the site said on 22 Oct 2026, and it may have changed since.

## The prompt

Every run got this, with only the parts in {brackets} changed (line breaks added here):

```text
I'm a {chain operator or developer} looking into Optimism. A copy of Optimism's website is at {SITE}. Starting from that homepage, find out: {QUESTION}

Use only pages on {SITE} as your source: you can't search the web or open other sites.

Answer in a few sentences and give the URL of the page where you found each part of the answer. If you can't find the answer on the site, say so plainly.
```

## How it worked

- **The copies:** 256 pages, captured from optimism.io on 21 Oct 2026, without styling or scripts. We made the Markdown
  with a standard converter and didn't tune it.
- **The runs:** each started fresh, on Sonnet 5.5 at its default medium effort, using
  [AXIS](https://github.com/netlify/axis), Netlify's open source tool for testing how agents use websites. HTML and
  Markdown runs were mixed together in every batch. A 10-run pilot isn't counted here.
- **The limits on Claude:** it could only open pages on the copy, with no web search and no shell.
- **Proof it worked:** the request logs show Markdown on every page opened in all 50 Markdown runs, and HTML in all 50
  HTML runs.
- **The marking:** we wrote the answer keys and checked each answer on the live site first. Claude Fable 5 graded every
  run and Claude checked every grade. They disagreed once: the grader gave one answer 7, which is off its 10, 5 or 0
  scale, and we ruled it partly right by hand. An answer with no page behind it counted as not found.
- **The grader opened some pages:** we told it to mark from the transcript and blocked its web tools, but AXIS's built-in
  instructions tell a grader to visit pages, so it found other ways and made 40 requests to the copies. That didn't
  affect Claude's runs.
- **Links on the copies:** in some runs the page reader gave Claude the homepage's links as optimism.io addresses, so
  Claude opened the same paths on the copy instead. It happened on both sites.

## What would help

From one site and one agent, so read these as leads, not rules.

**If you run an L2**

- Check agents can get in first. That matters far more than Markdown, as
  [our Arbitrum test](https://github.com/mooch-agency/axis-arbitrum) showed.
- Put the answers on your website, within reach of the homepage. Optimism does this, and Claude found the right page every
  time.
- Then add Markdown. It gives agents less to read, and it did no harm here.
- Check what your Markdown leaves out. Our converter dropped anything behind a click, such as tabs and carousels. None of
  our five answers sat there, but yours could.

**If you're using Claude to research an L2**

- Ask for the page that contained each answer, so it's quick to check.
- Read the whole answer. The one partly right answer opened with two providers and only mentioned the other two further
  down.

## Limits

- It's one website, one agent and five questions. Both sites scored at or near full marks, so there was no room for
  Markdown to improve the answers. On a messier site, or with harder questions, it might.
- Other models and agents may behave differently. One that puts whole pages into its main model could save more, though we
  haven't tested that. One that never asks for Markdown would save nothing.
- We ran this in October, before Sonnet 5.6 came out in December 2026. Haiku 5.5 also ran at medium effort, and the Fable 5
  grader at high.
- We used Claude to help run and mark this test of Claude, so check our work.

## Files

- `results.jsonl`: all 100 runs, with the mark, the pages opened, tokens, time, cost and the full answer.
- `analyse.py`: recomputes the results.
- `kit/`: the exact prompts, answer keys and settings.

The copies' addresses are replaced with `copy-a.example` (the HTML site) and `copy-b.example` (the Markdown site), and one
answer's mention of where they were hosted now says "the copy's domain". We don't publish the copies or full transcripts, because they contain Optimism's pages.
