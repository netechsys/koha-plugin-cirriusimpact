# CirriusImpact Koha Plugin v1.3.14

**Release date:** 2026-12-02

**GitLab:** https://smsgit2.cgsis.com/tcr/koha-plugin-cirriusimpact/-/releases/v1.3.14
**GitHub:** https://github.com/netechsys/koha-plugin-cirriusimpact/releases/tag/v1.3.14

## Summary

Digest notices name two titles and then say how many more. The automatic-renewal digest keeps a renewal that succeeded on the last allowed renewal.

## Changes

- `AUTO_RENEWALS_DGST` treats `auto_renew_final` and `auto_unseen_final` as successful renewals. Those items stay in the message and in the exported item list.
- SMS and phone digests name two titles and then add "and N more" (Spanish: "y N mas", French: "et N de plus"). This covers AUTO_RENEWALS_DGST, PREDUEDGST, DUEDGST, HOLDDGST, ODUE, ODUE2, and ODUE3, in English, Spanish, and French.
- The exported item list still includes every item on the notice. Only the patron-facing sentence is shortened.
- A library that edited a notice keeps that wording and is listed for review.

## Upgrade

Upload `koha-plugin-cirriusimpact-v1.3.14.kpz` via **Koha Administration → Plugins**. Shipped digest notices are rewritten. A notice the library changed stays in place and is listed on Configure.
