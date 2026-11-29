# AI conversation history repeats a live reply

Evidence comes from build 188 logs exported on November 28 at 16:37–16:38 and the supplied screenshots. Analysis and edits stay local; no cloud build or live AI request was made.

The glasses report two distinct capture intervals: 16:36:32–16:36:36 (166 frames, 3.32 seconds), and 16:36:50–16:36:54 (163 frames, 3.26 seconds). Each interval uploads once. HTTP responses arrive at 16:37:00 and 16:37:13 with two slightly different weather answers. The user cannot recall how many times they spoke, so these logs do not establish duplicate capture of a single utterance.

At 16:37:26, `visitLog/getVisitLog` returns question/answer records 5136/5137 and 5139/5140. The old refresh code appends all local live messages after this history page. A reply already present in history therefore remains visible a second time. The screenshot's two historical pairs plus the additional identical live answer match this path. This log uses `glasses.mocoviso.com`; the separate earlier wine responses use `glasses-en.mocoviso.com`.

The fix retains each history record's server ID and stable local identity. Voice responses record their upload start and receipt window. A history row can reconcile one live message only when role, exact text and creation time match that window, allowing five seconds of clock difference. A consumed server row cannot remove a later repeated question. History-first/response-later ordering is handled as well. Unmatched live messages and pending image work remain visible; orphan timestamps and repeated server IDs are removed. No content-based global deduplication is performed.

The voice endpoint does not return the corresponding history record IDs. Missing IDs, invalid dates or larger clock differences therefore retain unmatched live messages rather than guessing; direct IDs in voice responses would eliminate this limitation.

Regression cases cover refresh overlap, repeated equal questions, repeated refresh, late responses, pagination overlap, pending image work, malformed dates and account reset. They use production session/model code with only UIKit import and external IO isolated by the existing local probe generator. Local syntax/source verification is recorded separately. This Windows host has no Swift/Xcode compiler: native regression execution and iPhone rendering remain pending a user-requested package/device run. Build stays 188.
