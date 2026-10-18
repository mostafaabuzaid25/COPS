// Cosmetic step-completeness indicator for the guided rule editor.
// Marks a step done when its required inputs are non-empty. Server-side
// validation in cops_rule_validate() remains authoritative.
(function () {
  "use strict";

  function stepComplete(step) {
    var num = step.getAttribute("data-rule-step");
    var has = function (sel) {
      return step.querySelectorAll(sel).length > 0;
    };
    var nonEmpty = function (sel) {
      var els = step.querySelectorAll(sel);
      for (var i = 0; i < els.length; i++) {
        var v = els[i].value;
        if (v === null || String(v).trim() === "") return false;
      }
      return els.length > 0;
    };
    switch (num) {
      case "1":
        return has("select");
      case "2":
        return true; // scope type always selected; value optional per type
      case "3":
        if (!has("input,select")) return true; // service rules have no threshold row
        return nonEmpty("input[type=number],select");
      default:
        return true;
    }
  }

  function refresh(root) {
    var steps = root.querySelectorAll(".cops-rule-step");
    for (var i = 0; i < steps.length; i++) {
      steps[i].classList.toggle("cops-rule-step-done", stepComplete(steps[i]));
    }
  }

  function bind(root) {
    if (!root || root.getAttribute("data-cops-steps-bound") === "1") return;
    root.setAttribute("data-cops-steps-bound", "1");
    root.addEventListener("input", function () { refresh(root); });
    root.addEventListener("change", function () { refresh(root); });
    refresh(root);
  }

  function scan() {
    var editors = document.querySelectorAll(".cops-rule-steps");
    for (var i = 0; i < editors.length; i++) bind(editors[i]);
  }

  if (typeof MutationObserver === "function") {
    new MutationObserver(scan).observe(document.body, { childList: true, subtree: true });
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", scan);
  } else {
    scan();
  }
})();
