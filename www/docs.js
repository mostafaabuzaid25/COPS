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
})();
