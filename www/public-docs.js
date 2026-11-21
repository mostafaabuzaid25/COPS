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

  function decodedUrl(value) {
    var decoded = (value || "").trim();
    for (var attempt = 0; attempt < 4; attempt += 1) {
      try {
        var next = decodeURIComponent(decoded);
        if (next === decoded) break;
        decoded = next;
      } catch (error) {
        return "";
      }
    }
    return decoded;
  }

  function safeUrl(value, image) {
    var decoded = decodedUrl(value);
    if (!decoded) return !image;
    if (/[\u0000-\u0020\u007f\\]/.test(decoded)) return false;
    var probe = decoded.toLowerCase();
    if (probe.indexOf("//") === 0) return false;
    if (probe.indexOf("#") === 0) return !image;
    if (/^https?:\/\//.test(probe)) return true;
    if (!image && /^mailto:/.test(probe)) return true;
    if (probe.indexOf("/") === 0) return probe.indexOf("//") !== 0;
    if (/^[a-z][a-z0-9+.-]*:/.test(probe)) return false;
    return true;
  }

  var allowedTags = {
    A: true, ARTICLE: true, BLOCKQUOTE: true, BR: true, CODE: true,
    DEL: true, DETAILS: true, DIV: true, EM: true, H1: true, H2: true, H3: true,
    H4: true, H5: true, H6: true, HR: true, IMG: true, INPUT: true,
    LI: true, OL: true, P: true, PRE: true, SPAN: true, STRONG: true,
    SUMMARY: true, TABLE: true, TBODY: true, TD: true, TH: true, THEAD: true,
    TR: true, UL: true
  };
  var allowedClasses = {
    "cops-public-article": true,
    "cops-doc-reader-meta": true,
    "cops-doc-reader-meta-copy": true,
    "cops-doc-reader-category": true,
    "cops-doc-reader-stats": true,
    "cops-doc-markdown": true,
    "cops-doc-anchor": true
  };

  function clearAttributes(node) {
    Array.prototype.slice.call(node.attributes || []).forEach(function (attribute) {
      node.removeAttribute(attribute.name);
    });
  }

  function sanitizeElement(node) {
    if (!allowedTags[node.tagName]) {
      node.remove();
      return;
    }

    var tag = node.tagName;
    var href = tag === "A" ? (node.getAttribute("href") || "") : "";
    var source = tag === "IMG" ? (node.getAttribute("src") || "") : "";
    var title = node.getAttribute("title") || "";
    var alt = node.getAttribute("alt") || "";
    var className = node.getAttribute("class") || "";
    var id = node.getAttribute("id") || "";
    var align = node.getAttribute("align") || "";
    var start = node.getAttribute("start") || "";
    var checked = node.hasAttribute("checked");
    var inputType = node.getAttribute("type") || "";
    clearAttributes(node);

    if (tag === "A") {
      if (href && safeUrl(href, false)) {
        node.setAttribute("href", href);
        if (/^(?:https?:|mailto:)/i.test(href)) {
          node.setAttribute("target", "_blank");
          node.setAttribute("rel", "noopener noreferrer");
        }
      }
      if (title) node.setAttribute("title", title);
      return;
    }
    if (tag === "IMG") {
      if (!source || !safeUrl(source, true)) {
        node.remove();
        return;
      }
      node.setAttribute("src", source);
      node.setAttribute("alt", alt);
      if (title) node.setAttribute("title", title);
      return;
    }
    if (tag === "INPUT") {
      if (inputType.toLowerCase() !== "checkbox") {
        node.remove();
        return;
      }
      node.setAttribute("type", "checkbox");
      node.setAttribute("disabled", "");
      if (checked) node.setAttribute("checked", "");
      return;
    }
    if (tag === "CODE" && /^language-[A-Za-z0-9_-]+$/.test(className)) {
      node.setAttribute("class", className);
      return;
    }
    if ((tag === "TH" || tag === "TD") && /^(left|center|right)$/.test(align)) {
      node.setAttribute("align", align);
      return;
    }
    if (tag === "OL" && /^[0-9]+$/.test(start)) {
      node.setAttribute("start", start);
      return;
    }
    if (className && allowedClasses[className]) {
      if (className === "cops-doc-anchor") {
        if (!/^[A-Za-z0-9-]+$/.test(id)) {
          node.remove();
          return;
        }
        node.setAttribute("id", id);
        node.setAttribute("aria-hidden", "true");
      }
      node.setAttribute("class", className);
    }
  }

  function sanitizedArticleFragment(html) {
    var template = document.createElement("template");
    template.innerHTML = html;
    Array.prototype.slice.call(template.content.querySelectorAll("*"))
      .forEach(sanitizeElement);
    return template.content;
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
      if (!safeUrl(href, false)) {
        link.removeAttribute("href");
        return;
      }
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

  function updateArticleImages() {
    var html = document.documentElement;
    // Only data-theme="light" selects light styles; :root defaults are dark.
    var dark = html.getAttribute("data-theme") !== "light";
    var assets = article.querySelectorAll(".cops-doc-markdown img, .cops-doc-markdown a[href]");
    Array.prototype.forEach.call(assets, function (asset) {
      var attribute = asset.tagName === "IMG" ? "src" : "href";
      var src = asset.getAttribute(attribute) || "";
      var match = src.match(/^(?:\.?\/)?documentation-assets\/([^\/]+?)(-dark)?(\.svg)(\?v=[a-f0-9]+)?$/);
      if (!match) return;
      var newSrc = "/documentation-assets/" + match[1] + (dark ? "-dark" : "") + match[3] + (match[4] || "");
      if (src !== newSrc) asset.setAttribute(attribute, newSrc);
      if (attribute === "href") {
        asset.target = "_blank";
        asset.rel = "noopener noreferrer";
      }
    });
  }

  function currentFragment() {
    try { return decodeURIComponent(window.location.hash.slice(1)); }
    catch (error) { return ""; }
  }

  function scrollBehavior() {
    return window.matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";
  }

  function setUrl(doc, replace, fragment) {
    var url = new URL(window.location.href);
    url.searchParams.set("doc", doc.id);
    url.hash = fragment || "";
    window.history[replace ? "replaceState" : "pushState"]({ doc: doc.id }, "", url);
  }

  function showError(message) {
    article.textContent = "";
    var error = element("div", "cops-public-error");
    error.appendChild(element("strong", "", "Documentation unavailable"));
    error.appendChild(element("span", "", message));
    article.appendChild(error);
    toc.textContent = "";
  }

  function activate(doc, push, fragment) {
    if (!doc) return;
    if (!/^articles\/[a-z0-9][a-z0-9-]*\.html$/.test(doc.article || "")) {
      showError("The documentation catalog contains an invalid article path.");
      return;
    }
    current = doc;
    activeLabel.textContent = doc.title;
    renderNavigation();
    article.classList.add("cops-public-docs-loading");
    article.setAttribute("aria-busy", "true");
    var thisRequest = ++requestNumber;

    fetch(doc.article, { credentials: "omit", cache: "no-cache" })
      .then(function (response) {
        if (!response.ok) throw new Error("HTTP " + response.status);
        return response.text();
      })
      .then(function (html) {
        if (thisRequest !== requestNumber) return;
        var fragmentNode = sanitizedArticleFragment(html);
        article.textContent = "";
        article.appendChild(fragmentNode);
        article.classList.remove("cops-public-docs-loading");
        article.setAttribute("aria-busy", "false");
        buildToc();
        bindArticleLinks();
        updateArticleImages();
        setUrl(doc, !push, fragment);
        if (push && content) content.focus({ preventScroll: true });
        if (fragment) {
          window.setTimeout(function () {
            var target = document.getElementById(fragment);
            if (target) target.scrollIntoView({ behavior: scrollBehavior(), block: "start" });
          }, 20);
        } else if (push && content) {
          content.scrollIntoView({ behavior: scrollBehavior(), block: "start" });
        }
      })
      .catch(function () {
        if (thisRequest !== requestNumber) return;
        article.classList.remove("cops-public-docs-loading");
        article.setAttribute("aria-busy", "false");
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
    activate(byId(id) || byId("documentation-center") || catalog[0], false, currentFragment());
  });

  var copsThemeObserver = new MutationObserver(function (mutations) {
    mutations.forEach(function (m) {
      if (m.attributeName === "data-theme") updateArticleImages();
    });
  });
  copsThemeObserver.observe(document.documentElement, { attributes: true });

  renderFeatures();
  renderNavigation();
  var initialId = new URL(window.location.href).searchParams.get("doc");
  activate(byId(initialId) || byId("documentation-center") || catalog[0], false, currentFragment());
})();
