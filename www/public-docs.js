(function () {
  "use strict";

  var catalogNode = document.getElementById("cops-public-doc-catalog");
  if (!catalogNode) return;

  var catalog;
  try {
    catalog = JSON.parse(catalogNode.textContent || "[]");
  } catch (error) {
    catalog = [];
  }

  var nav = document.getElementById("public-doc-nav");
  var count = document.getElementById("public-doc-count");
  var search = document.getElementById("public-doc-search");
  var clear = document.getElementById("public-doc-clear");
  var article = document.getElementById("public-doc-article");
  var activeLabel = document.getElementById("public-doc-active");
  var toc = document.getElementById("public-doc-toc");
  var features = document.getElementById("public-doc-features");
  var share = document.getElementById("public-doc-share");
  var print = document.getElementById("public-doc-print");
  var content = document.getElementById("public-doc-content");
  var current = null;
  var requestNumber = 0;

  function byId(id) {
    return catalog.find(function (doc) { return doc.id === id; }) || null;
  }

  function normalizedTerms(value) {
    return (value || "").trim().toLowerCase().split(/\s+/).filter(Boolean);
  }

  function filteredCatalog(value) {
    var terms = normalizedTerms(value);
    if (!terms.length) return catalog.slice();
    return catalog.filter(function (doc) {
      var text = [doc.title, doc.summary, doc.category, doc.audience,
        doc.keywords, doc.path].join(" ").toLowerCase();
      return terms.every(function (term) { return text.indexOf(term) !== -1; });
    });
  }

  function element(name, className, text) {
    var node = document.createElement(name);
    if (className) node.className = className;
    if (typeof text === "string") node.textContent = text;
    return node;
  }

  function selectButton(doc, featured) {
    var button = element("button", featured ? "cops-doc-feature" : "cops-doc-nav-button");
    button.type = "button";
    button.dataset.docId = doc.id;

    if (featured) {
      button.appendChild(element("span", "cops-doc-feature-icon", "◇"));
      var featureCopy = element("span", "cops-doc-feature-copy");
      featureCopy.appendChild(element("span", "cops-doc-feature-title", doc.title));
      featureCopy.appendChild(element("span", "cops-doc-feature-summary", doc.summary));
      button.appendChild(featureCopy);
      button.appendChild(element("span", "cops-doc-feature-arrow", "→"));
    } else {
      button.appendChild(element("span", "cops-doc-nav-icon", "◇"));
      var navCopy = element("span", "cops-doc-nav-copy");
      navCopy.appendChild(element("span", "cops-doc-nav-title", doc.title));
      navCopy.appendChild(element("span", "cops-doc-nav-audience", doc.audience));
      button.appendChild(navCopy);
    }

    button.addEventListener("click", function () { activate(doc, true); });
    return button;
  }

  function renderFeatures() {
    features.textContent = "";
    catalog.filter(function (doc) { return doc.featured; }).forEach(function (doc) {
      features.appendChild(selectButton(doc, true));
    });
  }

  function renderNavigation() {
    var docs = filteredCatalog(search.value);
    var categories = [];
    docs.forEach(function (doc) {
      if (categories.indexOf(doc.category) === -1) categories.push(doc.category);
    });
    nav.textContent = "";
    count.textContent = String(docs.length);

    if (!docs.length) {
      var empty = element("div", "cops-docs-no-results");
      empty.appendChild(element("strong", "", "No matching guide"));
      empty.appendChild(element("span", "", "Try a feature, workflow, or component name."));
      nav.appendChild(empty);
      return;
    }

    categories.forEach(function (category) {
      var group = element("div", "cops-doc-nav-group");
      group.appendChild(element("div", "cops-doc-nav-category", category));
      docs.filter(function (doc) { return doc.category === category; }).forEach(function (doc) {
        var button = selectButton(doc, false);
        if (current && current.id === doc.id) {
          button.classList.add("is-active");
          button.setAttribute("aria-current", "page");
        }
        group.appendChild(button);
      });
      nav.appendChild(group);
    });
  }

  function buildToc() {
    toc.textContent = "";
    var headings = article.querySelectorAll(".cops-doc-markdown h2, .cops-doc-markdown h3");
    if (!headings.length) return;
    toc.appendChild(element("div", "cops-doc-toc-title", "On this page"));
    headings.forEach(function (heading) {
      var anchor = heading.previousElementSibling;
      if (!anchor || !anchor.classList.contains("cops-doc-anchor") || !anchor.id) return;
      var link = element("a", "cops-doc-toc-link level-" + heading.tagName.slice(1), heading.textContent.trim());
      link.href = "#" + anchor.id;
      toc.appendChild(link);
    });
  }

  function articlePath(currentPath, href) {
    try {
      var resolved = new URL(href, "https://documentation.invalid/" + currentPath);
      return decodeURIComponent(resolved.pathname.replace(/^\//, ""));
    } catch (error) {
      return "";
    }
  }

  function bindArticleLinks() {
    article.querySelectorAll("a[href]").forEach(function (link) {
      var href = link.getAttribute("href") || "";
      if (/^(https?:|mailto:)/i.test(href)) {
        link.target = "_blank";
        link.rel = "noopener noreferrer";
        return;
      }
      if (!/\.md(?:#.*)?$/i.test(href) || !current) return;
      link.addEventListener("click", function (event) {
        var fragment = href.indexOf("#") >= 0 ? href.slice(href.indexOf("#") + 1) : "";
        var path = articlePath(current.path, href.replace(/#.*$/, ""));
        var target = catalog.find(function (doc) { return doc.path === path; });
        if (!target) return;
        event.preventDefault();
        activate(target, true, fragment);
      });
    });
  }

  function setUrl(doc, replace) {
    var url = new URL(window.location.href);
    url.searchParams.set("doc", doc.id);
    url.hash = "";
    window.history[replace ? "replaceState" : "pushState"]({ doc: doc.id }, "", url);
  }

  function showError(message) {
    article.innerHTML = "";
    var error = element("div", "cops-public-error");
    error.appendChild(element("strong", "", "Documentation unavailable"));
    error.appendChild(element("span", "", message));
    article.appendChild(error);
    toc.textContent = "";
  }

  function activate(doc, push, fragment) {
    if (!doc) return;
    current = doc;
    activeLabel.textContent = doc.title;
    renderNavigation();
    article.classList.add("cops-public-docs-loading");
    var thisRequest = ++requestNumber;

    fetch(doc.article, { credentials: "omit", cache: "no-cache" })
      .then(function (response) {
        if (!response.ok) throw new Error("HTTP " + response.status);
        return response.text();
      })
      .then(function (html) {
        if (thisRequest !== requestNumber) return;
        article.innerHTML = html;
        article.classList.remove("cops-public-docs-loading");
        buildToc();
        bindArticleLinks();
        setUrl(doc, !push);
        if (fragment) {
          window.setTimeout(function () {
            var target = document.getElementById(fragment);
            if (target) target.scrollIntoView({ behavior: "smooth", block: "start" });
          }, 20);
        } else if (push && content) {
          content.scrollIntoView({ behavior: "smooth", block: "start" });
        }
      })
      .catch(function () {
        if (thisRequest !== requestNumber) return;
        article.classList.remove("cops-public-docs-loading");
        showError("The published article could not be loaded. Please try again later.");
      });
  }

  function copyPublicLink() {
    var text = window.location.href;
    var done = function () {
      share.textContent = "Link copied";
      share.classList.add("cops-public-share-ok");
      window.setTimeout(function () {
        share.textContent = "Copy link";
        share.classList.remove("cops-public-share-ok");
      }, 1800);
    };
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(done).catch(function () {});
      return;
    }
    var temporary = document.createElement("textarea");
    temporary.value = text;
    temporary.setAttribute("readonly", "");
    temporary.style.position = "fixed";
    temporary.style.opacity = "0";
    document.body.appendChild(temporary);
    temporary.select();
    try { if (document.execCommand("copy")) done(); } catch (error) {}
    temporary.remove();
  }

  search.addEventListener("input", renderNavigation);
  clear.addEventListener("click", function () {
    search.value = "";
    renderNavigation();
    search.focus();
  });
  share.addEventListener("click", copyPublicLink);
  print.addEventListener("click", function () { window.print(); });
  window.addEventListener("popstate", function () {
    var id = new URL(window.location.href).searchParams.get("doc");
    activate(byId(id) || byId("documentation-center") || catalog[0], false);
  });

  renderFeatures();
  renderNavigation();
  var initialId = new URL(window.location.href).searchParams.get("doc");
  activate(byId(initialId) || byId("documentation-center") || catalog[0], false);
})();
