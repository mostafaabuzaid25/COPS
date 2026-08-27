// -----------------------------------------------------------------------------
// network-topology.js — client-side progressive network topology tree
// -----------------------------------------------------------------------------

(function() {
  "use strict";

  var TREE_ID = "cops-network-tree";
  var $tree = null;

  // Pending reveal/highlight state used by search.
  var pending = { reveals: [], highlights: {} };

  // Build a DOM-safe attribute selector value.
  function copsTreeEscapeAttr(value) {
    return (value || "").replace(/"/g, "&quot;").replace(/'/g, "&#39;");
  }

  function copsTreeFindById(id) {
    if (!id) return $tree;
    if (!$tree) return $();
    return $tree.find('li[data-id="' + copsTreeEscapeAttr(id) + '"]');
  }

  function copsTreeFindChildrenContainer(id) {
    if (!id) return $tree;
    var $li = copsTreeFindById(id);
    return $li.children('.cops-tree-children');
  }

  function copsTreeParentId(id) {
    if (!id) return null;
    var parts = id.split('/');
    if (parts.length <= 2) return '';
    return parts.slice(0, -2).join('/');
  }

  function copsTreeDepth(id) {
    return id ? id.split('/').length : 0;
  }

  function copsTreeIsRootLoaded() {
    return $tree && $tree.data('loaded') === true;
  }

  function copsTreeIsLoaded(id) {
    if (!id) return copsTreeIsRootLoaded();
    var $li = copsTreeFindById(id);
    return $li.length > 0 && $li.data('loaded') === true;
  }

  function copsTreeIsExpanded(id) {
    if (!id) return true;
    var $li = copsTreeFindById(id);
    return $li.length > 0 && $li.hasClass('cops-tree-expanded');
  }

  function copsTreeIsVisible($li) {
    return $li.is(':visible') || $tree.is(':visible');
  }

  function copsTreeIconForType(type) {
    switch (type) {
      case 'zone': return '●';
      case 'cluster': return '▣';
      case 'subnet': return '▬';
      case 'host': return '▪';
      case 'interface': return '◈';
      case 'ip': return '◉';
      default: return '•';
    }
  }

  function copsTreeFindingsHtml(node) {
    if (!node.findings) return '';
    var f = node.findings;
    var parts = [];
    if (f.critical > 0) parts.push('<span class="cops-tree-finding cops-tree-finding-bad">' + f.critical + '</span>');
    if (f.warning > 0) parts.push('<span class="cops-tree-finding cops-tree-finding-warn">' + f.warning + '</span>');
    if (f.info > 0) parts.push('<span class="cops-tree-finding cops-tree-finding-info">' + f.info + '</span>');
    return parts.length ? '<span class="cops-tree-findings">' + parts.join('') + '</span>' : '';
  }

  // Create a single tree node <li>.
  function copsTreeBuildNode(node) {
    var hasChildren = node.hasChildren === true || (node.children && node.children.length > 0);
    var colorStyle = node.color ? ' style="color:' + node.color + ';"' : '';
    var countHtml = (typeof node.count === 'number') ? '<span class="cops-tree-count">' + node.count + '</span>' : '';
    var icon = '<span class="cops-tree-icon"' + colorStyle + '>' + copsTreeIconForType(node.type) + '</span>';
    var findings = copsTreeFindingsHtml(node);

    var toggle = '';
    if (hasChildren) {
      toggle = '<span class="cops-tree-toggle" role="button" tabindex="0" aria-label="Expand">+</span>';
    } else {
      toggle = '<span class="cops-tree-toggle-spacer"></span>';
    }

    var $li = $([
      '<li class="cops-tree-node" data-id="' + copsTreeEscapeAttr(node.id) + '"',
      ' data-type="' + node.type + '"',
      ' data-has-children="' + (hasChildren ? 'true' : 'false') + '"',
      ' data-loaded="false">',
      '<div class="cops-tree-node-content">',
      toggle,
      icon,
      '<span class="cops-tree-label">' + $('<div>').text(node.label).html() + '</span>',
      countHtml,
      findings,
      '</div>',
      '</li>'
    ].join(''));

    $li.on('click', '.cops-tree-toggle', function(e) {
      e.stopPropagation();
      copsTreeToggleNode(node.id);
    });

    $li.on('click', '.cops-tree-label', function(e) {
      e.stopPropagation();
      copsTreeSelectNode(node.id, node.label);
    });

    return $li;
  }

  // Render children into the tree or into a parent node.
  function copsTreeShowChildren(parentId, children) {
    if (!$tree) return;

    var $container, $parentLi;
    if (!parentId) {
      $container = $tree;
      $tree.empty();
      $tree.data('loaded', true);
    } else {
      $parentLi = copsTreeFindById(parentId);
      if ($parentLi.length === 0) return;
      $parentLi.children('.cops-tree-children').remove();
      $container = $('<ul class="cops-tree-children"></ul>');
      $parentLi.append($container);
      $parentLi.data('loaded', true);
      $parentLi.addClass('cops-tree-expanded');
      $parentLi.find('.cops-tree-toggle').html('−');
    }

    if (!children || children.length === 0) return;

    for (var i = 0; i < children.length; i++) {
      var node = children[i];
      if (!node || !node.id) continue;
      var $li = copsTreeBuildNode(node);
      $container.append($li);

      // If the payload already contains nested children (e.g. expand-all)
      // render them recursively and mark the node loaded.
      if (node.children && node.children.length > 0) {
        copsTreeShowChildren(node.id, node.children);
      }
    }

    copsTreeProcessReveals();
    copsTreeApplyHighlights();
  }

  // Expand a node that has not yet been loaded.
  function copsTreeExpandNode(id) {
    if (!id || copsTreeIsLoaded(id)) {
      // already loaded: just make sure it is visible
      if (id) copsTreeSetExpanded(id, true);
      return;
    }
    var $li = copsTreeFindById(id);
    if ($li.length > 0) $li.addClass('cops-tree-loading');
    Shiny.setInputValue('cops_network_tree_expand', id, {priority: 'event'});
  }

  function copsTreeSetExpanded(id, expand) {
    if (!id) return;
    var $li = copsTreeFindById(id);
    if ($li.length === 0) return;
    var $ul = $li.children('.cops-tree-children');
    if (expand) {
      if ($ul.length > 0) $ul.show();
      $li.addClass('cops-tree-expanded');
      $li.find('.cops-tree-toggle').html('−');
    } else {
      if ($ul.length > 0) $ul.hide();
      $li.removeClass('cops-tree-expanded');
      $li.find('.cops-tree-toggle').html('+');
    }
  }

  function copsTreeToggleNode(id) {
    if (!id) return;
    var $li = copsTreeFindById(id);
    if ($li.length === 0) return;
    if ($li.data('loaded') !== true) {
      copsTreeExpandNode(id);
    } else {
      copsTreeSetExpanded(id, !$li.hasClass('cops-tree-expanded'));
    }
  }

  function copsTreeSelectNode(id, label) {
    if (!$tree) return;
    $tree.find('.cops-tree-selected').removeClass('cops-tree-selected');
    var $li = copsTreeFindById(id);
    $li.addClass('cops-tree-selected');
    Shiny.setInputValue('cops_network_tree_select', id, {priority: 'event'});
    copsTreeUpdateBreadcrumb(id, label);
  }

  function copsTreeUrlDecode(s) {
    try { return decodeURIComponent(s); } catch (e) { return s; }
  }

  function copsTreeUpdateBreadcrumb(id, label) {
    var $crumb = $('#cops-network-tree-breadcrumb');
    if ($crumb.length === 0) return;
    if (!id) {
      $crumb.text('Select a node for details').attr('title', '');
      return;
    }
    var parts = id.split('/');
    var path = [];
    var cur = '';
    for (var i = 0; i + 1 < parts.length; i += 2) {
      cur = cur ? cur + '/' + parts[i] + '/' + parts[i + 1] : parts[i] + '/' + parts[i + 1];
      var $li = copsTreeFindById(cur);
      var partLabel = copsTreeUrlDecode(parts[i + 1]);
      if ($li.length > 0) {
        partLabel = $li.find('.cops-tree-label').first().text() || partLabel;
      }
      path.push(partLabel);
    }
    if (path.length === 0 && label) path.push(label);
    if (path.length === 0) path.push(id);
    $crumb.text(path.join(' > ')).attr('title', id);
  }

  // ---- search / reveal ----------------------------------------------------

  function copsTreeDoSearch() {
    var $input = $('#network_search');
    if ($input.length === 0) return;
    var q = $input.val() || '';
    Shiny.setInputValue('cops_network_tree_search', q, {priority: 'event'});
  }

  function copsTreeReveal(ids) {
    if (!ids || ids.length === 0) return;
    pending.reveals = [];
    pending.highlights = {};

    var ancestors = {};
    for (var i = 0; i < ids.length; i++) {
      var id = ids[i];
      pending.highlights[id] = true;
      var pid = copsTreeParentId(id);
      while (pid !== null) {
        ancestors[pid] = true;
        if (pid === '') break;
        pid = copsTreeParentId(pid);
      }
    }

    // Include the match IDs themselves in the reveal list; they need to be
    // loaded so they can be highlighted.
    for (var j = 0; j < ids.length; j++) {
      ancestors[ids[j]] = true;
    }

    pending.reveals = Object.keys(ancestors).sort(function(a, b) {
      return copsTreeDepth(a) - copsTreeDepth(b);
    });

    copsTreeProcessReveals();
  }

  function copsTreeProcessReveals() {
    if (!$tree) return;

    // Make sure the root is loaded before revealing anything deep.
    if (!copsTreeIsRootLoaded()) {
      copsTreeExpandNode('');
      return;
    }

    var progressed = false;
    var stillPending = [];

    for (var i = 0; i < pending.reveals.length; i++) {
      var id = pending.reveals[i];
      if (id === '') {
        // root is already loaded by the guard above
        continue;
      }
      if (copsTreeIsLoaded(id)) {
        continue;
      }
      var pid = copsTreeParentId(id);
      if (pid === '') {
        pid = null;
      }
      if (pid === null || copsTreeIsLoaded(pid)) {
        copsTreeExpandNode(id);
        progressed = true;
      } else {
        stillPending.push(id);
      }
    }

    pending.reveals = stillPending;

    // If nothing moved this cycle but we still have pending ancestors,
    // expand their parents one by one in depth order.  This is a fallback
    // for the unlikely case where a parent was not automatically requested.
    if (!progressed && pending.reveals.length > 0) {
      var next = pending.reveals[0];
      var p = copsTreeParentId(next);
      if (p !== null && !copsTreeIsLoaded(p)) {
        copsTreeExpandNode(p);
      }
    }

    copsTreeApplyHighlights();
  }

  function copsTreeApplyHighlights() {
    if (!$tree) return;
    $tree.find('.cops-tree-match').removeClass('cops-tree-match');

    if (Object.keys(pending.highlights).length === 0) return;

    for (var id in pending.highlights) {
      if (!pending.highlights.hasOwnProperty(id)) continue;
      var $li = copsTreeFindById(id);
      if ($li.length > 0) {
        $li.find('.cops-tree-label').first().addClass('cops-tree-match');
        // Make sure every ancestor is expanded so the match is visible.
        var pid = copsTreeParentId(id);
        while (pid !== null && pid !== '') {
          copsTreeSetExpanded(pid, true);
          pid = copsTreeParentId(pid);
        }
      }
    }
  }

  // ---- toolbar actions ----------------------------------------------------

  function copsTreeExpandAll() {
    if (!$tree) return;
    Shiny.setInputValue('cops_network_tree_expand_all', 1, {priority: 'event'});
  }

  function copsTreeCollapseAll() {
    if (!$tree) return;
    $tree.find('.cops-tree-node').removeClass('cops-tree-expanded');
    $tree.find('.cops-tree-children').hide();
    $tree.find('.cops-tree-toggle').html('+');
  }

  // Simple zoom using CSS zoom. Ctrl/Cmd + wheel zooms in/out; scrollbars pan.
  var copsTreeZoom = 1;

  function copsTreeApplyZoom() {
    if ($tree) $tree.css('zoom', copsTreeZoom);
  }

  function copsTreeZoomBy(delta) {
    copsTreeZoom = Math.max(0.5, Math.min(3.0, copsTreeZoom + delta));
    copsTreeApplyZoom();
  }

  function copsTreeZoomReset() {
    copsTreeZoom = 1;
    copsTreeApplyZoom();
  }

  function copsTreeResetView() {
    if (!$tree) return;
    $('#network_search').val('');
    Shiny.setInputValue('cops_network_tree_search', '', {priority: 'event'});
    $tree.empty().removeData('loaded');
    copsTreeZoomReset();
    pending.reveals = [];
    pending.highlights = {};
    copsTreeExpandNode('');
  }

  // ---- init ----------------------------------------------------------------

  function copsTreeBind() {
    if ($tree && $tree.length > 0) return;
    $tree = $('#' + TREE_ID);
    if ($tree.length === 0) return;

    $tree.on('keyup', function(e) {
      if (e.key === 'Enter' || e.keyCode === 13) {
        var $active = $tree.find('.cops-tree-selected');
        if ($active.length > 0) {
          copsTreeToggleNode($active.data('id'));
        }
      }
    });

    $tree.on('wheel', function(e) {
      if (e.ctrlKey || e.metaKey) {
        e.preventDefault();
        copsTreeZoomBy(e.originalEvent.deltaY > 0 ? -0.1 : 0.1);
      }
    });

    // Initial root load.
    if (!copsTreeIsRootLoaded()) {
      copsTreeExpandNode('');
    }
  }

  // Custom Shiny message handlers.
  if (typeof Shiny !== 'undefined' && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler('cops:tree-children', function(message) {
      copsTreeBind();
      if ($tree.length > 0) {
        copsTreeShowChildren(message.id, message.children);
      }
    });

    Shiny.addCustomMessageHandler('cops:tree-search', function(message) {
      copsTreeBind();
      if (message.query) {
        copsTreeReveal(message.ids || []);
      } else {
        // empty query: just clear highlights and collapse
        $tree.find('.cops-tree-match').removeClass('cops-tree-match');
      }
    });
  }

  // Re-bind when the network tree UI is rendered by Shiny.
  $(document).on('shiny:value', function(event) {
    if (event && event.name === 'network_tree') {
      $tree = null;
      copsTreeBind();
    }
  });

  // Expose toolbar actions to the global scope so inline onclick handlers work.
  window.copsTreeExpandAll = copsTreeExpandAll;
  window.copsTreeCollapseAll = copsTreeCollapseAll;
  window.copsTreeResetView = copsTreeResetView;
  window.copsTreeDoSearch = copsTreeDoSearch;

  // Search as the user types (debounced).
  var searchTimer = null;
  $(document).on('keyup', '#network_search', function() {
    if (searchTimer) clearTimeout(searchTimer);
    searchTimer = setTimeout(copsTreeDoSearch, 250);
  });
})();
