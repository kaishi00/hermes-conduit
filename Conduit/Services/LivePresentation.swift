import Foundation

/// The comment right after the doctype (a line break between them or not)
/// opts into presentation mode. Ordinary
/// pages, including documents that quote the marker, keep their usual viewer.
enum LivePresentation {
    static let marker = "<!-- conduit:slides-v1 -->"

    static func recognizes(_ html: String) -> Bool {
        html.prefix(256).range(of: #"^[\t\n\f\r ]*<!doctype html>[\t\n\f\r ]*<!-- conduit:slides-v1 -->"#,
                               options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let prompt = """
    Create a presentation about [topic] for [audience]. Publish it as a new Hermes Live Page using conduit_page_publish and return its Live Page card. Use a clear opening, one key idea per slide, and a specific closing recommendation.

    Make it a self-contained HTML document. Start with <!doctype html> followed on the next line by <!-- conduit:slides-v1 -->. In the body place the slides inside one <main data-conduit-deck>. Each slide must be a direct <section data-conduit-slide> child with its own heading. Use responsive CSS and keep every slide readable on a phone; no CDN, external fonts, JavaScript, or custom navigation needed. Conduit adds presentation controls. Keep the unpresented HTML usable as a scrolling document. When I ask for revisions, publish a new version of the same page, not a duplicate.
    """

    static func prelude(previous: String, next: String, countLabel: String, navigationLabel: String,
                        controlFontSize: Double = 16) -> String {
        let labels = [previous, next, countLabel, navigationLabel]
        // An HTML parser must never see a closing script tag in label data.
        guard let data = try? JSONEncoder().encode(labels),
              let encoded = String(data: data, encoding: .utf8) else { return "" }
        let safe = encoded.replacingOccurrences(of: "<", with: "\\u003c")
        let size = controlFontSize.isFinite ? Int(min(max(controlFontSize, 16), 64).rounded()) : 16
        return css(controlFontSize: size) + "<script>\n" + "(\(runtime))(\(safe));" + "\n</script>"
    }

    private static func css(controlFontSize: Int) -> String {
        """
        <style>
        html.conduit-presenting{--conduit-slide-control-size:\(controlFontSize)px}
        html.conduit-presenting body{padding-bottom:calc(var(--conduit-slide-control-size) * 3.75 + .5rem + env(safe-area-inset-bottom))!important}
        html.conduit-presenting [data-conduit-slide][hidden]{display:none!important}
        #conduit-slide-controls{position:fixed;z-index:2147483646;right:0;bottom:0;left:0;
          background:#171923;color:#fff;display:flex;align-items:center;justify-content:center;
          gap:clamp(.25rem,3vw,1rem);min-height:3.5em;padding:.25rem .5rem max(.25rem,env(safe-area-inset-bottom));
          font:600 var(--conduit-slide-control-size) -apple-system,BlinkMacSystemFont,sans-serif}
        #conduit-slide-controls button{border:1px solid #a0a9bc;background:#242a38;color:#fff;
          border-radius:.7rem;font:inherit;font-size:1.3em;min-width:44px;min-height:44px;width:2.3em;height:1.8em;cursor:pointer}
        #conduit-slide-controls button:disabled{opacity:.4;cursor:default}
        #conduit-slide-controls button:focus-visible{outline:3px solid #a9d3ff;outline-offset:2px}
        #conduit-slide-count{min-width:min(4em,24vw);text-align:center;font-variant-numeric:tabular-nums}
        </style>
        """
    }

    private static let runtime = #"""
    function(labels) {
      function mount() {
        const deck = document.querySelector('main[data-conduit-deck]');
        if (!deck) return;
        const slides = Array.from(deck.children).filter(child => child.matches('section[data-conduit-slide]'));
        if (!slides.length) return;

        let index = 0;
        const bar = document.createElement('nav');
        bar.id = 'conduit-slide-controls';
        bar.setAttribute('aria-label', labels[3]);
        const control = (label, symbol) => {
          const button = document.createElement('button');
          button.type = 'button';
          button.setAttribute('aria-label', label);
          button.textContent = symbol;
          return button;
        };
        const previous = control(labels[0], '←');
        const next = control(labels[1], '→');
        const count = document.createElement('span');
        count.id = 'conduit-slide-count';
        count.setAttribute('aria-live', 'polite');
        bar.append(previous, count, next);
        document.body.append(bar);
        document.documentElement.classList.add('conduit-presenting');

        function show(requested) {
          index = Math.min(slides.length - 1, Math.max(0, requested));
          slides.forEach((slide, position) => { slide.hidden = position !== index; });
          const step = (index + 1).toLocaleString() + ' / ' + slides.length.toLocaleString();
          count.textContent = step;
          count.setAttribute('aria-label', labels[2] + ' ' + step);
          previous.disabled = index === 0;
          next.disabled = index === slides.length - 1;
          window.scrollTo(0, 0);
        }

        previous.addEventListener('click', () => show(index - 1));
        next.addEventListener('click', () => show(index + 1));
        document.addEventListener('keydown', event => {
          if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey ||
              event.target?.closest?.('input,textarea,select,[contenteditable]')) return;
          const to = {ArrowLeft: index - 1, ArrowRight: index + 1, PageUp: index - 1,
                      PageDown: index + 1, Home: 0, End: slides.length - 1}[event.key];
          if (typeof to !== 'number') return;
          event.preventDefault();
          show(to);
        });
        let touch = null;
        deck.addEventListener('touchstart', event => {
          const point = event.touches[0];
          touch = event.touches.length === 1 && !event.target?.closest?.('a,button,input,textarea,select,[contenteditable]')
            ? {x: point.clientX, y: point.clientY} : null;
        }, {passive: true});
        deck.addEventListener('touchcancel', () => { touch = null; }, {passive: true});
        deck.addEventListener('touchend', event => {
          const point = event.changedTouches[0];
          const start = touch;
          touch = null;
          if (!start || !point || event.touches.length) return;
          const dx = point.clientX - start.x, dy = point.clientY - start.y;
          if (Math.abs(dx) >= 60 && Math.abs(dx) > 1.5 * Math.abs(dy)) show(index + (dx < 0 ? 1 : -1));
        }, {passive: true});
        show(0);
      }
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', mount, {once: true});
      else mount();
    }
    """#
}
