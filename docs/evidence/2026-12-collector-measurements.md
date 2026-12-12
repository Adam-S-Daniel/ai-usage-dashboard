# Collector measurements, December 2026

Dated figures moved out of `AGENTS.md` (prompt-audit sweep issue
Adam-S-Daniel/ai-usage-dashboard#86), which keeps each rule and a pointer here.
Verbatim, with the dates they were taken.

## The week's inferred rise, for scale

This is the paragraph that followed the "Weights against the meter" section's weight comparison in AGENTS.md.

That week's inferred rise, for scale: 7.9 points "Cloud, inferred", 7.5 of it beside cloud sessions with no log on the laptop and 6.8 between midnight and 10 AM Eastern; 30 cloud sessions had 13.6 points of tokens the service counted beyond their logs, of which `trace()` placed 2.4 before traces linked to sessions.

## Calibrating the Duet credit (2026-12-05)

Measured 2026-12-05 at 11 AM Eastern: Duet's settings said $322.91 of the $500 week used; the collector's 10:54 AM run had $296.56 at list prices (an older screenshot's $282.04 differed by $14.52 of timing alone). So the logs held about 92% of what Duet counted; the likely rest is work no session log holds (Duet's own calls around a chat, tool fees) and logs not read yet, none of it verified.
