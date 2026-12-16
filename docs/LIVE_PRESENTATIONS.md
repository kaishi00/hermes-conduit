# Live Pages presentations

1. Open **Live Pages** (the tab or from **Places**) and select **Create presentation**.
2. Replace the topic and audience in the draft, then send it to Hermes. Nothing is sent until you tap Send.
3. Open the published Live Page and select **Present slides**. Use the on-screen arrows, swipe horizontally, or press the arrow keys on a connected keyboard. **Done** returns to the original page. The controls use your text size at launch; changing appearance or text size while presenting does not reload the deck.
4. Ask Hermes to republish the same page when revising it. The existing version menu still works. **Share** exports the original HTML, which remains readable as a scrolling document.

Try the [three-slide sample deck](examples/live-presentation.html), or use it as the starting point for your own design.

## Authoring contract

Publish through the existing Live Pages tool. Start with a standard HTML doctype, then the exact opt-in comment (a newline is optional):

```html
<!doctype html>
<!-- conduit:slides-v1 -->
<html lang="en">
<head><meta charset="utf-8"><title>Decision brief</title></head>
<body>
<main data-conduit-deck>
  <section data-conduit-slide><h1>Decision brief</h1><p>Start with the decision.</p></section>
  <section data-conduit-slide><h2>Why now</h2><p>Show the evidence.</p></section>
  <section data-conduit-slide><h2>Next steps</h2><p>Name the owner and date.</p></section>
</main>
</body>
</html>
```

Style the content as responsive HTML and keep slide sections direct children of the deck. Conduit supplies slide navigation only in presentation mode. Ordinary Live Pages are unchanged. Present mode uses the existing isolated web preview without the host storage bridge. It does not add a canvas editor, speaker notes, or PowerPoint export.

The new button and presentation viewer are iPhone/iPad only. On desktop the same artifact still opens as a Live Page with all slides visible; there is no desktop presentation mode in this change. The notifier, widget, search, and share routes are unchanged.

The Artifacts chip and the per-bot overview keep their existing lists; they still open marked decks in the regular viewer, where **Present slides** is available. Starting a new deck is only offered in the main Live Pages list.
