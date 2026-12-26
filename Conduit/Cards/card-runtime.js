/*
 * Conduit's card runtime: runs a composed card's state, code and binds.
 *
 * One file for every Conduit. The iPhone app and Conduit for desktop load it
 * byte for byte (as they copy card-schema.json) as the script of a Web
 * Worker, one worker per card, inside a sandbox with no network; the host
 * stops a worker that runs too long. Tests load it with Node.
 *
 * The host sends {op: "load", id, card, saved} with the normalized card and
 * the state saved for it, then {op: "event", id, event} for each change the
 * user makes: {path, value}, where path is "sections.2.items.1" or
 * "actions.0" and value is a field's new value (none for a run button). Each
 * answer is {id, card, state, errors}: the card with every bind's value
 * and each field's latest value put in, otherwise as it came (its state,
 * code, binds and ons kept, so every path still names the same element),
 * the whole state to keep, and what went wrong (a bind that threw keeps its
 * starting value).
 *
 * What comes back is still untrusted: the host checks it with the same
 * rules as any card before drawing it (lengths, tones, plain messages).
 */
(function (root) {
  "use strict";

  var LIMITS = { text: 500, value: 2000, change: 40, label: 80, target: 1000 };
  // A button under the card says less than one in a section.
  var MAX_ACTION_LABEL = 40;
  var TONES = ["neutral", "accent", "good", "warning", "bad"];
  var NAME = /^[A-Za-z_$][A-Za-z0-9_$]*$/;
  // The words card_schema.py's _JS_RESERVED refuses: a name here can't be a
  // state value or a value derive gives, or every bind would fail to compile.
  var RESERVED = ("break case catch class const continue debugger default delete do else enum export extends " +
    "false finally for function if import in instanceof new null return super switch this throw true try typeof " +
    "var void while with yield let static implements interface package private protected public await async " +
    "arguments eval undefined NaN Infinity globalThis self state derive value __proto__").split(" ");
  // card_schema.plain_message: what a send button may say as the user's own
  // message. A bound target that isn't one keeps its starting value, so the
  // host's check never drops a button the runtime drew.
  var MENTION = /@[\p{L}\p{N}_\/.~]/u;
  function plain(text) {
    return !(text.charAt(0) === "/" || text.charAt(0) === "!" || MENTION.test(text) || text.indexOf("`") >= 0);
  }
  // card_schema.clean_text: control characters become spaces, the hidden
  // ones (bidi controls, zero-width space, word joiner, BOM) are dropped.
  var HIDDEN = /[\u202A-\u202E\u2066-\u2069\u200B\u2060\uFEFF]/g;
  function clean(text) {
    return text.replace(/[\u0000-\u001F\u007F-\u009F]/g, " ").replace(HIDDEN, "");
  }
  // What a text field shows: as clean, but its line breaks and the spaces at
  // its ends stay, or a space between two words goes as its user types it.
  function cleanTyped(text) {
    return text.replace(/\r\n?/g, "\n").replace(/[\u0000-\u0009\u000B-\u001F\u007F-\u009F]/g, " ").replace(HIDDEN, "");
  }
  function usable(name) {
    return typeof name === "string" && NAME.test(name) && RESERVED.indexOf(name) < 0;
  }
  var STATE_TYPES = ["number", "text", "on", "numbers", "texts"];
  var MAX_ERRORS = 20;
  var MAX_ERROR = 500;
  var MAX_TEXT = 500;
  var MAX_TEXTS = 100;
  var MAX_TEXTS_ITEM = 200;
  var MAX_NUMBERS = 200;
  // A chart's and a table's sizes, as card-schema.json has them.
  var MAX_POINTS = 60;
  var MAX_LABEL = 24;
  var MAX_ROWS = 50;
  var MAX_CELL = 80;
  var MAX_VALUE = 1e12;

  function copy(value) {
    return value === undefined ? undefined : JSON.parse(JSON.stringify(value));
  }

  // One error as the host hears it. A card writes its own errors, so each is
  // cut here, before the worker copies the answer to the host.
  function said(where, error) {
    var text;
    try {
      text = String(error && error.message ? error.message : error);
    } catch (unreadable) {
      text = "an error that can't be read";
    }
    var full = where ? where + ": " + text : text;
    return full.length > MAX_ERROR ? full.slice(0, MAX_ERROR - 1) + "\u2026" : full;
  }

  // A value of a state type, or undefined when it isn't one.
  function coerce(type, value) {
    if (type === "number") {
      return typeof value === "number" && isFinite(value) ? value : undefined;
    }
    if (type === "text") {
      return typeof value === "string" ? value.slice(0, MAX_TEXT) : undefined;
    }
    if (type === "on") {
      return typeof value === "boolean" ? value : undefined;
    }
    if (type === "numbers") {
      if (!Array.isArray(value)) return undefined;
      var numbers = value.slice(0, MAX_NUMBERS);
      return numbers.every(function (item) { return typeof item === "number" && isFinite(item); }) ? numbers : undefined;
    }
    if (type === "texts") {
      if (!Array.isArray(value)) return undefined;
      var texts = value.slice(0, MAX_TEXTS);
      if (!texts.every(function (item) { return typeof item === "string"; })) return undefined;
      return texts.map(function (item) { return item.slice(0, MAX_TEXTS_ITEM); });
    }
    return undefined;
  }

  // A field's text value as a state value of the type it writes.
  function fromField(type, value) {
    if (type === "number") {
      var number = typeof value === "number" ? value : Number(value);
      return typeof value === "string" && value.trim() === "" ? undefined : coerce("number", number);
    }
    if (type === "on") {
      if (typeof value === "boolean") return value;
      return value === "on" ? true : value === "off" ? false : undefined;
    }
    return coerce(type, value);
  }

  // A value as the text a card shows: whole numbers with no point, others
  // in their shortest form.
  function asText(value) {
    if (typeof value === "number") return isFinite(value) ? String(value) : undefined;
    if (typeof value === "boolean") return value ? "on" : "off";
    if (typeof value === "string") return value;
    return undefined;
  }

  // The first `limit` characters as the host counts them: an emoji is one, never half of one.
  function cut(text, limit) {
    return Array.from(text).slice(0, limit).join("");
  }

  function dataText(value, limit) {
    var text = asText(value);
    return text === undefined ? undefined : cut(clean(text).trim(), limit).trim();
  }

  // A bound chart's labels and values together, since each has to fit the
  // other, or why they can't be drawn. One list of numbers is its first
  // series'; a list of lists is one per series, in the card's order.
  function chartWith(chart, labels, values) {
    var out = copy(chart);
    if (labels !== undefined) {
      if (!Array.isArray(labels)) return "labels must be a list";
      out.labels = Array.from(labels.slice(0, MAX_POINTS)).map(function (label) { return dataText(label, MAX_LABEL) || "\u2026"; });
    }
    if (values !== undefined) {
      if (!Array.isArray(values)) return "values must be a list of numbers";
      var lists = values.length && values.every(function (line) { return line && typeof line === "object"; })
        ? values.map(function (line) { return Array.isArray(line) ? line : line.values; }) : [values];
      // One flat list may leave the other series (a target line) as they are.
      var flat = lists.length === 1 && lists[0] === values;
      if (!flat && lists.length !== out.series.length) return "values needs one list for each of the chart's " + out.series.length + " series";
      for (var l = 0; l < lists.length; l++) {
        if (!Array.isArray(lists[l]) || !Array.from(lists[l]).every(function (value) { return typeof value === "number" && isFinite(value); })) {
          return "values must be numbers";
        }
        out.series[l].values = lists[l].slice(0, MAX_POINTS).map(function (value) {
          return Math.min(MAX_VALUE, Math.max(-MAX_VALUE, value));
        });
      }
    }
    if (!out.labels.length) return "a chart needs a label";
    if (out.series.some(function (line) { return line.values.length !== out.labels.length; })) {
      return "a chart needs one value for each label";
    }
    if (["pie", "donut", "histogram"].indexOf(out.kind) >= 0 && out.series[0].values.some(function (value) { return value < 0; })) {
      return "a " + out.kind + "'s values are never negative";
    }
    return out;
  }

  // A bound table's rows as text cells, or why they can't be drawn. None is
  // a table with only its columns: a filter can match nothing.
  function rowsFor(table, rows) {
    if (!Array.isArray(rows)) return "rows must be a list of rows";
    var width = table.columns.length;
    var out = [];
    for (var r = 0; r < rows.length && r < MAX_ROWS; r++) {
      if (!Array.isArray(rows[r]) || rows[r].length !== width) return "each row needs " + width + " cells";
      // From a copy, so an empty slot is a cell too.
      out.push(Array.from(rows[r]).map(function (cell) { return dataText(cell, MAX_CELL) || "\u2013"; }));
    }
    return out;
  }

  function each(card, visit) {
    (card.sections || []).forEach(function (section, s) {
      (section.items || []).forEach(function (element, i) { visit(element, "sections." + s + ".items." + i); });
    });
    (card.actions || []).forEach(function (button, a) { visit(button, "actions." + a); });
  }

  function find(card, path) {
    var found = null;
    each(card, function (element, where) { if (where === path) found = element; });
    return found;
  }

  function handlerNames(card) {
    var names = [];
    each(card, function (element) {
      if (usable(element.on) && names.indexOf(element.on) < 0) {
        names.push(element.on);
      }
    });
    return names;
  }

  function compile(card) {
    if (typeof card.code !== "string" || !card.code.trim()) return { derive: null, handlers: {} };
    var names = handlerNames(card);
    var body = '"use strict";\n' + card.code + "\n;return {derive: typeof derive === \"function\" ? derive : null, " +
      "handlers: {" + names.map(function (name) {
        return JSON.stringify(name) + ": typeof " + name + " === \"function\" ? " + name + " : null";
      }).join(", ") + "}};";
    // The card's own code: the sandbox, not this file, is what keeps it in.
    var program = (new Function(body))(); // eslint-disable-line no-new-func
    // Code that returns early (a stray top-level return) gives back
    // something else: then nothing of it runs.
    if (!program || typeof program !== "object" || typeof program.handlers !== "object" || !program.handlers) {
      throw new Error("the code returned before its functions were read");
    }
    return program;
  }

  function createCard(card, saved) {
    var types = Object.create(null);
    var state = Object.create(null);
    // What the user last put in each field no state value holds.
    var typed = Object.create(null);
    (card.state || []).forEach(function (entry) {
      if (!entry || !usable(entry.name)) return;
      for (var t = 0; t < STATE_TYPES.length; t++) {
        var type = STATE_TYPES[t];
        if (Object.prototype.hasOwnProperty.call(entry, type)) {
          var value = coerce(type, entry[type]);
          if (value !== undefined) {
            types[entry.name] = type;
            state[entry.name] = value;
          }
          return;
        }
      }
    });
    if (saved && typeof saved === "object") {
      Object.keys(types).forEach(function (name) {
        var value = coerce(types[name], saved[name]);
        if (value !== undefined) state[name] = value;
      });
    }

    var errors = [];
    function fail(where, error) {
      if (errors.length < MAX_ERRORS) {
        errors.push(said(where, error));
      }
    }

    var program = { derive: null, handlers: {} };
    try {
      program = compile(card);
    } catch (error) {
      fail("code", error);
    }

    var expressions = {};
    function evaluate(expr, scope) {
      var names = Object.keys(scope);
      var key = names.join(",") + "\u0000" + expr;
      if (!expressions[key]) {
        expressions[key] = new Function(names.join(","), '"use strict"; return (' + expr + "\n);"); // eslint-disable-line no-new-func
      }
      return expressions[key].apply(null, names.map(function (name) { return scope[name]; }));
    }

    // Applies what a handler returns: only the card's own state values, each
    // of its own type.
    function apply(patch, where) {
      if (!patch || typeof patch !== "object" || Array.isArray(patch)) return false;
      var changed = false;
      Object.keys(patch).forEach(function (name) {
        if (!usable(name) || !Object.prototype.hasOwnProperty.call(types, name)) {
          fail(where, "no state value named " + name);
          return;
        }
        var value = coerce(types[name], patch[name]);
        if (value === undefined) {
          fail(where, name + " must be " + types[name]);
          return;
        }
        if (JSON.stringify(value) !== JSON.stringify(state[name])) {
          state[name] = value;
          changed = true;
        }
      });
      return changed;
    }

    function scope() {
      var values = Object.create(null);
      Object.keys(state).forEach(function (name) { values[name] = copy(state[name]); });
      if (program.derive) {
        try {
          var derived = program.derive(copy(state));
          if (derived && typeof derived === "object" && !Array.isArray(derived)) {
            Object.keys(derived).forEach(function (name) {
              if (usable(name) && !Object.prototype.hasOwnProperty.call(values, name)) values[name] = derived[name];
            });
          }
        } catch (error) {
          fail("derive", error);
        }
      }
      return values;
    }

    function resolve(element, where, values) {
      var out = copy(element);
      if (Object.prototype.hasOwnProperty.call(typed, where)) out.value = typed[where];
      var data = {};
      // One of a chart's binds threw: the other's would name the wrong values.
      var halfDone = false;
      (element.bind || []).forEach(function (bind, b) {
        var at = where + ".bind." + b;
        var value;
        try {
          value = evaluate(bind.expr, values);
        } catch (error) {
          fail(at, error);
          if (bind.to === "labels" || bind.to === "values") halfDone = true;
          return;
        }
        if (bind.to === "labels" || bind.to === "values" || bind.to === "rows") {
          data[bind.to] = value === undefined ? null : value;
        } else if (bind.to === "progress") {
          if (typeof value === "number" && isFinite(value)) out.progress = Math.min(1, Math.max(0, value));
          else fail(at, "progress must be a number");
        } else if (bind.to === "tone") {
          if (TONES.indexOf(value) >= 0) out.tone = value;
          else fail(at, "tone must be one of " + TONES.join(", "));
        } else if (Object.prototype.hasOwnProperty.call(LIMITS, bind.to)) {
          var text = asText(value);
          if (text === undefined) {
            fail(at, bind.to + " must be text, a number or true or false");
          } else {
            // As the host will read it, so its check never drops an element
            // the runtime drew and the paths stay the same.
            var typing = bind.to === "value" && element.kind === "field" && element.input === "text";
            var limit = bind.to === "label" && where.indexOf("actions.") === 0 ? MAX_ACTION_LABEL : LIMITS[bind.to];
            text = typing ? cut(cleanTyped(text), limit) : cut(clean(text), limit).trim();
            if (typing || (!text && bind.to === "value" && element.kind === "field")) {
              // A field with nothing in it draws empty, not back at its
              // start: both Conduits take an empty bound value as empty,
              // and keep the starting one when the key is missing.
              out.value = text;
            } else if (!text) {
              fail(at, bind.to + " can't be empty");
            } else if (((bind.to === "target" && element.action === "send") ||
                        (bind.to === "label" && element.action === "tap")) && !plain(text)) {
              // A tap sends its label as the user's message, as a send button sends its target.
              fail(at, "a message can't start with / or !, mention anyone or hold a backtick");
            } else {
              out[bind.to] = text;
            }
          }
        }
      });
      if (element.kind === "chart" && element.chart && !halfDone && (data.labels !== undefined || data.values !== undefined)) {
        var chart = chartWith(element.chart, data.labels, data.values);
        if (typeof chart === "string") fail(where, chart);
        else out.chart = chart;
      }
      if (element.kind === "table" && element.table && data.rows !== undefined) {
        var rows = rowsFor(element.table, data.rows);
        if (typeof rows === "string") fail(where, rows);
        else out.table.rows = rows;
      }
      return out;
    }

    function render() {
      var values = scope();
      var drawn = {};
      Object.keys(card).forEach(function (key) {
        if (key !== "sections" && key !== "actions") drawn[key] = copy(card[key]);
      });
      if (card.sections) {
        drawn.sections = card.sections.map(function (section, s) {
          var out = {};
          Object.keys(section).forEach(function (key) { if (key !== "items") out[key] = copy(section[key]); });
          out.items = (section.items || []).map(function (element, i) {
            return resolve(element, "sections." + s + ".items." + i, values);
          });
          return out;
        });
      }
      if (card.actions) {
        drawn.actions = card.actions.map(function (button, a) { return resolve(button, "actions." + a, values); });
      }
      var answer = { card: drawn, state: copy(state), errors: errors.slice() };
      errors.length = 0;
      return answer;
    }

    function call(name, value, where) {
      var handler = program.handlers[name];
      if (typeof handler !== "function") {
        fail(where, "the code has no function " + name);
        return false;
      }
      try {
        return apply(handler(copy(state), copy(value)), where);
      } catch (error) {
        fail(where, error);
        return false;
      }
    }

    function dispatch(event) {
      var where = event && typeof event.path === "string" ? event.path : "";
      var element = find(card, where);
      if (!element) {
        fail("event", "no element at " + where);
        return render();
      }
      if (element.kind === "field" || element.input) {
        var bound = (element.bind || []).filter(function (bind) { return bind.to === "value"; })[0];
        if (bound && Object.prototype.hasOwnProperty.call(types, bound.expr)) {
          var value = fromField(types[bound.expr], event.value);
          if (value === undefined) fail(where, bound.expr + " must be " + types[bound.expr]);
          else apply(function () { var patch = {}; patch[bound.expr] = value; return patch; }(), where);
        } else if (!bound) {
          // No state value holds it, so the card keeps it, or the next
          // answer would draw the field back at its starting value.
          var shown = asText(event.value);
          if (shown !== undefined) typed[where] = shown.slice(0, LIMITS.value);
        }
        if (typeof element.on === "string") call(element.on, event.value, where);
      } else if (element.action === "run" && typeof element.on === "string") {
        call(element.on, undefined, where);
      } else {
        fail(where, "nothing runs here");
      }
      return render();
    }

    return { render: render, dispatch: dispatch, state: function () { return copy(state); } };
  }

  var api = { createCard: createCard, version: 1 };
  root.ConduitCardRuntime = api;

  // In a worker: take away what a card could reach other cards or the
  // network with, then answer the host.
  if (typeof root.WorkerGlobalScope !== "undefined" && root instanceof root.WorkerGlobalScope) {
    ["BroadcastChannel", "Worker", "SharedWorker", "fetch", "XMLHttpRequest", "WebSocket", "EventSource",
      "WebTransport", "importScripts", "indexedDB", "caches", "navigator"].forEach(function (name) {
      try {
        Object.defineProperty(root, name, { value: undefined, writable: false, configurable: false });
      } catch (error) {
        try { delete root[name]; } catch (ignored) { /* not ours to take */ }
      }
    });
    var current = null;
    root.onmessage = function (message) {
      var data = message.data || {};
      var answer;
      try {
        if (data.op === "load") {
          current = createCard(data.card || {}, data.saved);
          answer = current.render();
        } else if (data.op === "event" && current) {
          answer = current.dispatch(data.event);
        } else {
          answer = { errors: ["nothing loaded"] };
        }
      } catch (error) {
        answer = { errors: [said("", error)] };
      }
      answer.id = data.id;
      root.postMessage(answer);
    };
  }
})(typeof globalThis !== "undefined" ? globalThis : this);
