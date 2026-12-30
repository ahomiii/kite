# Addresses and payment cards

Kite fills saved addresses and cards into forms, and offers to save new ones. `Sources/Kite/Autofill/`;
managed in Settings ▸ Passwords & autofill.

| File | What |
|---|---|
| `AutofillStore.swift` | `SavedAddress`, `SavedCard`, `autofill.json` (this user only), card numbers in the keychain |
| `AutofillScript.swift` | finds and fills fields (Kite's isolated world, every frame) |
| `AutofillManager.swift` | decides what is offered and filled, the save bubbles, the settings page's commands |

## Rules

* Nothing is filled by itself: the user picks it from the dropdown under a field. A card number also needs Touch ID.
* The security code is never saved or filled; the field gets the focus instead.
* Only fields the user can see are filled, only those next to the focused one (shipping, not billing), and typed text is kept. "Can see" (`visible` in `AutofillScript`): rendered, at least 12 px each way, opacity of at least 0.1 multiplied through every ancestor, no `clip-path` or `clip`, not clipped to under 12 px by an ancestor with `overflow: hidden/clip`, and, when its centre is on screen, nothing but its own label or an empty box above that point (`elementsFromPoint`). Off screen it can't be hit-tested, so the fields filled together must follow each other with no gap of more than 800 px (`near`): a long checkout fills completely, a field 5000 px below a newsletter form does not. What a sent form is read from (saving) keeps the plain rendered check. Left open: an overlay with `pointer-events: none` is not seen by hit-testing, and a covered field below the screen is not either.
* A frame of another site is offered cards only for a card number field, and every card fill there asks first (name and expiry too).
* Cards need an encrypted page (and frame). Payment providers' frames (Stripe and others) are offered cards, with the
  frame's site named in the dropdown and the Touch ID prompt; frames of other sites never get addresses. Their place in
  the page comes from WebKit SPI (macOS 15.4+, `AgentFrames.toMain`); older systems offer nothing there.
* No offers in sign-in forms, search boxes or lone email fields. Private windows fill, and never save.
* Tabs an AI agent drives get nothing. After a card was filled, agents' scripts are off until the page navigates, and
  card numbers in fields read as their last four digits. A screenshot still shows what is on the page.
* A form that was sent is offered for saving once the page's address changes; "No thanks" lasts until Kite quits.

## Cost

Pages get one `focusin` listener. The script itself is loaded the first time a form field is focused.
From then on, what WebKit has to work for is asked late and shared (docs/performance.md, 2026-12-15): a field's `labels`
(a live list, found by walking the document) only if it has an id or is inside a label, and once for a whole form; what a
form's fields have around them once per focus or fill (`around` in `visible`); a sent form's layout only if it has a card
or a city and street; a click nothing at all until an address or card field was edited.

## Fields

`autocomplete` first, then names, labels and placeholders in English, Hungarian, German, French, Spanish and Italian
(`RULES`). Names are written family first for HU, JP, CN, TW, KR and VN.

## Test

`-KitePasswordTest YES -KitePasswordStore memory -KiteAutofillSelfTest YES` (header of `AutofillSelfTest.swift`).

## Not there

Importing addresses and cards from other browsers, sync, IBANs, separate house-number fields.
