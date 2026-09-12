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

  function handleSelected() {
    window.setTimeout(function () {
      var main = document.querySelector(".cops-docs-main");
      if (main) main.scrollIntoView({ behavior: "smooth", block: "start" });
      var reader = document.querySelector(".cops-doc-reader");
      if (reader) reader.focus({ preventScroll: true });
    }, 40);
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
    var html = document.documentElement;
    if (html.hasAttribute("data-theme")) {
      return html.getAttribute("data-theme") === "dark";
    }
    if (window.matchMedia) {
      return window.matchMedia("(prefers-color-scheme: dark)").matches;
    }
    return true;
  }

  function copsUpdateDocImages() {
    var dark = copsIsDarkTheme();
    var images = document.querySelectorAll(".cops-doc-markdown img");
    Array.prototype.forEach.call(images, function (img) {
      var src = img.getAttribute("src") || "";
      var match = src.match(/^(?:\.?\/)?documentation-assets\/([^\/]+?)(-dark)?(\.svg)$/);
      if (!match) return;
      var newSrc = "./documentation-assets/" + match[1] + (dark ? "-dark" : "") + match[3];
      if (src !== newSrc) {
        img.setAttribute("src", newSrc);
      }
    });
  }

  function copsWatchDocImages() {
    var target = document.querySelector(".cops-docs-workspace") || document.body;
    if (target) {
      var observer = new MutationObserver(function () { copsUpdateDocImages(); });
      observer.observe(target, { childList: true, subtree: true });
    }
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
