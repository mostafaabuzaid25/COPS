(function () {
  "use strict";

  function sendDocument(id) {
    if (!id || !window.Shiny || !Shiny.setInputValue) return;
    Shiny.setInputValue("docs_select_id", id, {
      priority: "event"
    });
  }

  function clearSearch() {
    var input = document.getElementById("docs_search");
    if (!input) return;
    input.value = "";
    input.dispatchEvent(new Event("input", { bubbles: true }));
    input.focus();
  }

  function printDocument() {
    if (!document.querySelector(".cops-doc-reader")) return;
    window.print();
  }

  function safeUrl(value) {
    var decoded = (value || "").trim();
    for (var attempt = 0; attempt < 4; attempt += 1) {
      try {
        var next = decodeURIComponent(decoded);
        if (next === decoded) break;
        decoded = next;
      } catch (error) {
        return false;
      }
    }
    if (!decoded || /[\u0000-\u0020\u007f\\]/.test(decoded)) return false;
    var probe = decoded.toLowerCase();
    if (probe.indexOf("//") === 0) return false;
    if (probe.indexOf("#") === 0) return true;
    if (/^(?:https?:\/\/|mailto:)/.test(probe)) return true;
    if (probe.indexOf("/") === 0) return probe.indexOf("//") !== 0;
    return !/^[a-z][a-z0-9+.-]*:/.test(probe);
  }

  document.addEventListener("click", function (event) {
    var selector = event.target.closest("[data-doc-id]");
    if (selector && selector.closest(".cops-docs-workspace")) {
      event.preventDefault();
      sendDocument(selector.getAttribute("data-doc-id"));
      return;
    }

    var clear = event.target.closest(".cops-doc-search-clear");
    if (clear) {
      event.preventDefault();
      clearSearch();
      return;
    }

    var print = event.target.closest("#docs_print");
    if (print) {
      event.preventDefault();
      printDocument();
      return;
    }

    var link = event.target.closest(".cops-doc-markdown a");
    if (!link) return;
    var href = link.getAttribute("href") || "";
    if (!safeUrl(href)) {
      event.preventDefault();
      link.removeAttribute("href");
      return;
    }
    if (/^(?:https?:|mailto:)/i.test(href)) {
      link.target = "_blank";
      link.rel = "noopener noreferrer";
      return;
    }
    if (!/\.md(?:#.*)?$/i.test(href)) return;
    event.preventDefault();
    if (!window.Shiny || !Shiny.setInputValue) return;
    Shiny.setInputValue("docs_link", {
      href: href,
      nonce: Date.now()
    }, { priority: "event" });
  });

  function scrollBehavior() {
    return window.matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";
  }

  var selectionObserver = null;
  var selectionTimer = null;
  var selectionCleanup = null;

  function focusSelectedReader() {
    var main = document.querySelector(".cops-docs-main");
    if (main) main.scrollIntoView({ behavior: scrollBehavior(), block: "start" });
    var reader = document.querySelector(".cops-doc-reader");
    if (reader) {
      reader.setAttribute("tabindex", "-1");
      reader.focus({ preventScroll: true });
    }
  }

  function handleSelected(message) {
    if (selectionObserver) selectionObserver.disconnect();
    window.clearTimeout(selectionTimer);
    window.clearTimeout(selectionCleanup);
    var output = document.getElementById("docs_reader");
    // The selection message can arrive before Shiny replaces the old reader.
    // Focus the new output after its DOM update as well as an unchanged guide.
    if (output) {
      selectionObserver = new MutationObserver(function () {
        window.clearTimeout(selectionTimer);
        selectionTimer = window.setTimeout(function () {
          focusSelectedReader();
          selectionObserver.disconnect();
        }, 0);
      });
      selectionObserver.observe(output, { childList: true, subtree: true });
      selectionCleanup = window.setTimeout(function () {
        if (selectionObserver) selectionObserver.disconnect();
      }, 1500);
    }
    selectionTimer = window.setTimeout(focusSelectedReader, 40);
  }

  function registerShinyHandler() {
    if (!window.Shiny || !Shiny.addCustomMessageHandler) return false;
    Shiny.addCustomMessageHandler("cops:docs-selected", handleSelected);
    return true;
  }

  if (!registerShinyHandler()) {
    if (window.jQuery) {
      window.jQuery(document).one("shiny:connected", registerShinyHandler);
    } else {
      document.addEventListener("shiny:connected", registerShinyHandler, { once: true });
    }
  }

  function copsIsDarkTheme() {
    // Measure the rendered page background rather than trusting the
    // data-theme attribute — it reflects the theme actually on screen.
    if (window.getComputedStyle && document.body) {
      var probe = document.createElement("div");
      probe.setAttribute("data-cops-theme-probe", "1");
      probe.style.cssText = "position:absolute;visibility:hidden;background:var(--cops-bg,#0b1017)";
      document.body.appendChild(probe);
      var bg = window.getComputedStyle(probe).backgroundColor;
      probe.parentNode.removeChild(probe);
      var m = (bg || "").match(/rgba?\(\s*(\d+)[,\s]+(\d+)[,\s]+(\d+)/);
      if (m) return (0.299 * +m[1] + 0.587 * +m[2] + 0.114 * +m[3]) < 128;
    }
    return document.documentElement.getAttribute("data-theme") !== "light";
  }

  function isThemeProbe(node) {
    return node && node.nodeType === 1 &&
           node.hasAttribute && node.hasAttribute("data-cops-theme-probe");
  }

  function copsUpdateDocImages() {
    var dark = copsIsDarkTheme();
    var assets = document.querySelectorAll(".cops-doc-markdown img, .cops-doc-markdown a[href]");
    Array.prototype.forEach.call(assets, function (asset) {
      var attribute = asset.tagName === "IMG" ? "src" : "href";
      var src = asset.getAttribute(attribute) || "";
      var match = src.match(/^(?:\.?\/)?documentation-assets\/([^\/]+?)(-dark)?(\.svg)(\?v=[a-f0-9]+)?$/);
      if (!match) return;
      var newSrc = "./documentation-assets/" + match[1] + (dark ? "-dark" : "") + match[3] + (match[4] || "");
      if (src !== newSrc) {
        asset.setAttribute(attribute, newSrc);
      }
      if (attribute === "href") {
        asset.target = "_blank";
        asset.rel = "noopener noreferrer";
      }
    });
  }

  var watchingDocImages = false;
  function copsWatchDocImages() {
    if (!document.body || watchingDocImages) return;
    watchingDocImages = true;
    var observer = new MutationObserver(function (mutations) {
      // Ignore mutations caused by copsIsDarkTheme's own probe node — without
      // this the probe's append/remove re-triggers the observer forever and
      // starves the page's main thread.
      var relevant = false;
      for (var i = 0; i < mutations.length && !relevant; i++) {
        var m = mutations[i];
        for (var j = 0; j < m.addedNodes.length; j++)
          if (!isThemeProbe(m.addedNodes[j])) { relevant = true; break; }
        if (!relevant) {
          for (var k = 0; k < m.removedNodes.length; k++)
            if (!isThemeProbe(m.removedNodes[k])) { relevant = true; break; }
        }
      }
      if (relevant) copsUpdateDocImages();
    });
    observer.observe(document.body, { childList: true, subtree: true });
    var themeObserver = new MutationObserver(function (mutations) {
      mutations.forEach(function (m) {
        if (m.attributeName === "data-theme") copsUpdateDocImages();
      });
    });
    themeObserver.observe(document.documentElement, { attributes: true });
  }

  function copsInitDocImages() {
    copsUpdateDocImages();
    copsWatchDocImages();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", copsInitDocImages);
  } else {
    copsInitDocImages();
  }

  document.addEventListener("shiny:connected", copsInitDocImages, { once: true });
})();
