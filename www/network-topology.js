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

  // Evidence chips: "stale" when the host carried no fresh agent evidence in
  // the snapshot; "lldp" when an interface has verified LLDP peer evidence.
  function copsTreeEvidenceHtml(node) {
    var parts = [];
    if (node.stale === true) {
      var t = 'No fresh collection evidence — data may be stale';
      if (node.evidence_at) t += ' (last collected ' + node.evidence_at + ')';
      parts.push('<span class="cops-tree-chip cops-tree-chip-stale" title="' +
        copsTreeEscapeAttr(t) + '">stale</span>');
    }
    if (node.evidence === 'lldp') {
      parts.push('<span class="cops-tree-chip cops-tree-chip-lldp" ' +
        'title="LLDP-verified peer evidence">lldp</span>');
    }
    if (node.evidence === 'ib_sm') {
      parts.push('<span class="cops-tree-chip cops-tree-chip-lldp" ' +
        'title="IB subnet-map verified peer evidence">ib</span>');
    }
    return parts.length ? '<span class="cops-tree-chips">' + parts.join('') + '</span>' : '';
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
      toggle = '<span class="cops-tree-toggle" role="button" tabindex="0" aria-label="Expand" aria-expanded="false">+</span>';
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
      '<span class="cops-tree-label" role="button" tabindex="0">' + $('<div>').text(node.label).html() + '</span>',
      countHtml,
      findings,
      copsTreeEvidenceHtml(node),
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
      $parentLi.find('.cops-tree-toggle').first()
        .html('−')
        .attr({'aria-expanded': 'true', 'aria-label': 'Collapse'});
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
      $li.find('.cops-tree-toggle').first()
        .html('−')
        .attr({'aria-expanded': 'true', 'aria-label': 'Collapse'});
    } else {
      if ($ul.length > 0) $ul.hide();
      $li.removeClass('cops-tree-expanded');
      $li.find('.cops-tree-toggle').first()
        .html('+')
        .attr({'aria-expanded': 'false', 'aria-label': 'Expand'});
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
    $tree.find('.cops-tree-toggle')
      .html('+')
      .attr({'aria-expanded': 'false', 'aria-label': 'Expand'});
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

    // Keyboard: Enter/Space on a focused toggle expands/collapses; on a
    // focused label it selects.  Falling back to the selected row keeps the
    // historical Enter-to-toggle behaviour when focus sits on the tree
    // container itself.
    $tree.on('keyup', function(e) {
      if (e.key !== 'Enter' && e.key !== ' ' && e.keyCode !== 13 && e.keyCode !== 32) return;
      var $active = $(document.activeElement);
      var $li = $active.closest('li.cops-tree-node');
      if ($li.length === 0 || !$.contains($tree[0], $li[0])) {
        $li = $tree.find('li.cops-tree-selected');
      }
      if ($li.length === 0) return;
      if ($active.hasClass('cops-tree-label')) {
        e.preventDefault();
        copsTreeSelectNode($li.data('id'), $li.find('.cops-tree-label').first().text());
      } else {
        e.preventDefault();
        copsTreeToggleNode($li.data('id'));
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
    if (!document.getElementById(TREE_ID)) return;
    if (searchTimer) clearTimeout(searchTimer);
    searchTimer = setTimeout(copsTreeDoSearch, 250);
  });
})();

(function() {
  "use strict";

  var state = {
    model: null,
    fingerprint: null,
    scale: 1,
    expanded: {},
    expandedHardware: {},
    expandedClusters: {},
    nodes: {},
    focus: {active: false, domains: [], subnets: [], nodes: {}},
    renderTimer: null,
    resizeObserver: null,
    mountObserver: null,
    mountOutput: null,
    boundFrame: null,
    drag: null
  };

  function escapeSelector(value) {
    if (window.CSS && typeof window.CSS.escape === 'function') return window.CSS.escape(value);
    return String(value).replace(/[^a-zA-Z0-9_-]/g, function(character) {
      return '\\' + character.charCodeAt(0).toString(16) + ' ';
    });
  }

  function element(tag, className, text) {
    var node = document.createElement(tag);
    if (className) node.className = className;
    if (typeof text !== 'undefined' && text !== null) node.textContent = text;
    return node;
  }

  function findingsBadges(findings) {
    var wrap = element('span', 'cops-net-findings');
    findings = findings || {};
    if (findings.critical > 0) wrap.appendChild(element('span', 'cops-net-finding-bad', findings.critical));
    if (findings.warning > 0) wrap.appendChild(element('span', 'cops-net-finding-warn', findings.warning));
    if (findings.info > 0) wrap.appendChild(element('span', 'cops-net-finding-info', findings.info));
    return wrap;
  }

  function metric(value, label) {
    var box = element('div', 'cops-net-metric');
    box.appendChild(element('div', 'cops-net-metric-value', value));
    box.appendChild(element('div', 'cops-net-metric-label', label));
    return box;
  }

  function renderNodes(cidr) {
    var holder = document.querySelector('.cops-net-flow-node-list[data-cidr="' + escapeSelector(cidr) + '"]');
    if (!holder) return;
    holder.textContent = '';
    var nodes = state.nodes[cidr] || [];
    if (!nodes.length) {
      holder.appendChild(element('div', 'cops-net-subnet-empty', 'No discovered nodes'));
      return;
    }
    var grouped = {};
    nodes.forEach(function(node) {
      var hardware = node.hardware_group || 'UNSPECIFIED';
      var cluster = node.cluster || 'Unassigned';
      if (!grouped[hardware]) grouped[hardware] = {};
      if (!grouped[hardware][cluster]) grouped[hardware][cluster] = [];
      grouped[hardware][cluster].push(node);
    });
    var fragment = document.createDocumentFragment();
    Object.keys(grouped).sort().forEach(function(hardware) {
      var hardwareKey = cidr + '\n' + hardware;
      var hardwareDetails = element('details', 'cops-net-flow-hardware-group');
      hardwareDetails.dataset.hardware = hardware;
      hardwareDetails.open = state.expandedHardware[hardwareKey] === true;
      var hardwareCount = Object.keys(grouped[hardware]).reduce(function(total, cluster) {
        return total + grouped[hardware][cluster].length;
      }, 0);
      var hardwareSummary = element('summary', 'cops-net-flow-branch-summary');
      hardwareSummary.appendChild(element('span', 'cops-net-flow-branch-icon', 'HW'));
      hardwareSummary.appendChild(element('span', 'cops-net-flow-branch-name', hardware));
      hardwareSummary.appendChild(element('span', 'cops-net-flow-branch-count', hardwareCount + (hardwareCount === 1 ? ' node' : ' nodes')));
      hardwareDetails.appendChild(hardwareSummary);
      hardwareDetails.addEventListener('toggle', function() {
        state.expandedHardware[hardwareKey] = hardwareDetails.open;
        // A hardware group is an operational shortcut: opening it reveals
        // every cluster and its node rows without requiring a second click.
        if (hardwareDetails.open) {
          Array.prototype.forEach.call(hardwareDetails.querySelectorAll('.cops-net-flow-cluster-group'), function(clusterDetails) {
            clusterDetails.open = true;
            state.expandedClusters[hardwareKey + '\n' + clusterDetails.dataset.cluster] = true;
          });
        }
        scheduleConnectors();
      });

      Object.keys(grouped[hardware]).sort().forEach(function(cluster) {
        var clusterKey = hardwareKey + '\n' + cluster;
        var clusterDetails = element('details', 'cops-net-flow-cluster-group');
        clusterDetails.dataset.cluster = cluster;
        clusterDetails._copsCidr = cidr;
        clusterDetails._copsNodes = grouped[hardware][cluster].sort(function(a, b) { return a.hostname.localeCompare(b.hostname); });
        clusterDetails.open = state.expandedClusters[clusterKey] === true;
        var clusterSummary = element('summary', 'cops-net-flow-branch-summary cops-net-flow-cluster-summary');
        clusterSummary.appendChild(element('span', 'cops-net-flow-branch-icon', 'CL'));
        clusterSummary.appendChild(element('span', 'cops-net-flow-branch-name', cluster));
        clusterSummary.appendChild(element('span', 'cops-net-flow-branch-count', grouped[hardware][cluster].length));
        clusterDetails.appendChild(clusterSummary);
        clusterDetails.addEventListener('toggle', function() { mountClusterRows(clusterDetails); state.expandedClusters[clusterKey] = clusterDetails.open; scheduleConnectors(); });
        hardwareDetails.appendChild(clusterDetails);
        mountClusterRows(clusterDetails);
      });
      fragment.appendChild(hardwareDetails);
    });
    holder.appendChild(fragment);
    applyFocus();
    scheduleConnectors();
  }

  function mountClusterRows(clusterDetails) {
    if (!clusterDetails._copsNodes) return;
    var nodes = clusterDetails._copsNodes;
    var cidr = clusterDetails._copsCidr;
    clusterDetails._copsNodes = null;
    nodes.forEach(function(node) {
      var row = element('button', 'cops-net-flow-node');
          row.type = 'button';
          row.dataset.nodeId = node.id;
          row.dataset.hostname = node.hostname;
          row.dataset.interface = node.primary_interface || '';
          row.setAttribute('aria-label', 'Open ' + node.hostname + ' topology interface details');
          var main = element('span', 'cops-net-flow-node-main');
          main.appendChild(element('span', 'cops-net-flow-node-name', node.hostname));
          main.appendChild(element('span', 'cops-net-flow-node-cluster', 'Cluster: ' + clusterDetails.dataset.cluster));
          main.appendChild(element('span', 'cops-net-flow-node-meta', [node.interfaces, node.addresses].filter(Boolean).join(' · ')));
          row.appendChild(main);
          row.appendChild(element('span', 'cops-net-flow-node-count', node.interface_count + (node.interface_count === 1 ? ' iface' : ' ifaces')));
          // Evidence chips: "lldp" marks peer-verified link evidence, "stale"
          // marks nodes with no fresh collection evidence in the snapshot.
          if (node.evidence === 'lldp') {
            var lldpChip = element('span', 'cops-net-flow-node-chip cops-net-flow-node-lldp', 'lldp');
            lldpChip.title = 'LLDP-verified peer evidence';
            row.appendChild(lldpChip);
          }
          if (node.evidence === 'ib_sm') {
            var ibChip = element('span', 'cops-net-flow-node-chip cops-net-flow-node-lldp', 'ib');
            ibChip.title = 'IB subnet-map verified peer evidence';
            row.appendChild(ibChip);
          }
          if (node.stale === true) {
            var staleChip = element('span', 'cops-net-flow-node-chip cops-net-flow-node-stale', 'stale');
            staleChip.title = 'No fresh collection evidence' + (node.evidence_at ? ' — last collected ' + node.evidence_at : '');
            row.appendChild(staleChip);
          }
          row.appendChild(findingsBadges(node.findings));
          row.addEventListener('click', function() {
            if (typeof Shiny === 'undefined') return;
            Shiny.setInputValue('cops_network_flow_node_target', {
              hostname: node.hostname,
              interface: node.primary_interface || '',
              cidr: cidr,
              nonce: Date.now()
            }, {priority: 'event'});
            window.setTimeout(function() {
              Shiny.setInputValue('node_click', node.hostname, {priority: 'event'});
            }, 0);
          });
      clusterDetails.appendChild(row);
    });
  }

  function requestNodes(cidr) {
    if (state.nodes.hasOwnProperty(cidr)) {
      renderNodes(cidr);
      return;
    }
    var holder = document.querySelector('.cops-net-flow-node-list[data-cidr="' + escapeSelector(cidr) + '"]');
    if (holder) holder.textContent = 'Loading nodes…';
    if (typeof Shiny !== 'undefined') {
      Shiny.setInputValue('cops_network_flow_expand', cidr, {priority: 'event'});
    }
  }

  function toggleSubnet(cidr, forceOpen) {
    var subnet = document.querySelector('.cops-net-flow-subnet[data-cidr="' + escapeSelector(cidr) + '"]');
    if (!subnet) return;
    var wasOpen = subnet.classList.contains('cops-net-flow-expanded');
    var open = typeof forceOpen === 'boolean' ? forceOpen : !wasOpen;
    subnet.classList.toggle('cops-net-flow-expanded', open);
    state.expanded[cidr] = open;
    var toggle = subnet.querySelector('.cops-net-flow-toggle');
    if (toggle) {
      toggle.textContent = open ? '−' : '+';
      toggle.setAttribute('aria-expanded', open ? 'true' : 'false');
    }
    if (open && (!wasOpen || !state.nodes.hasOwnProperty(cidr))) requestNodes(cidr);
    scheduleConnectors();
  }

  function subnetElement(subnet) {
    var wrap = element('div', 'cops-net-flow-subnet');
    wrap.dataset.cidr = subnet.cidr;

    var row = element('div', 'cops-net-subnet cops-net-flow-subnet-row');
    var toggle = element('button', 'cops-net-flow-toggle', '+');
    toggle.type = 'button';
    toggle.disabled = subnet.hasChildren !== true;
    toggle.setAttribute('aria-label', 'Expand nodes for ' + subnet.label);
    toggle.setAttribute('aria-expanded', 'false');
    toggle.addEventListener('click', function(event) {
      event.stopPropagation();
      toggleSubnet(subnet.cidr);
    });
    row.appendChild(toggle);

    var detail = element('button', 'cops-net-subnet-main cops-net-flow-detail');
    detail.type = 'button';
    detail.title = subnet.cidr + (subnet.density ? ' — ' + subnet.density + ' discovered' : '');
    detail.setAttribute('aria-label', 'Expand hardware groups and clusters for ' + subnet.label);
    detail.appendChild(element('span', 'cops-net-cidr', subnet.label));
    if (subnet.density) detail.appendChild(element('span', 'cops-net-density', subnet.density));
    detail.addEventListener('click', function() {
      toggleSubnet(subnet.cidr);
    });
    row.appendChild(detail);
    row.appendChild(element('span', 'cops-net-subnet-count', subnet.node_count));
    var info = element('button', 'cops-net-flow-info', 'Details');
    info.type = 'button';
    info.setAttribute('aria-label', 'Open details for subnet ' + subnet.label);
    info.addEventListener('click', function(event) {
      event.stopPropagation();
      if (typeof Shiny !== 'undefined') {
        Shiny.setInputValue('network_subnet_click', subnet.cidr, {priority: 'event'});
      }
    });
    row.appendChild(info);
    row.appendChild(findingsBadges(subnet.findings));
    wrap.appendChild(row);

    var nodes = element('div', 'cops-net-flow-node-list');
    nodes.dataset.cidr = subnet.cidr;
    wrap.appendChild(nodes);
    return wrap;
  }

  function domainElement(domain) {
    var card = element('section', 'cops-net-card cops-net-flow-domain');
    card.dataset.domain = domain.group;
    card.style.setProperty('--cops-net-domain-color', domain.color);

    var header = element('div', 'cops-net-header');
    header.appendChild(element('span', 'cops-net-title', domain.label));
    var status = element('span', 'cops-net-status cops-net-status-' + domain.status.kind);
    status.appendChild(element('span', 'cops-net-status-dot'));
    status.appendChild(document.createTextNode(domain.status.text));
    status.appendChild(findingsBadges(domain.findings));
    header.appendChild(status);
    card.appendChild(header);

    var metrics = element('div', 'cops-net-metrics');
    metrics.appendChild(metric(domain.node_count, domain.node_count === 1 ? 'Node' : 'Nodes'));
    metrics.appendChild(metric(domain.subnet_count, domain.subnet_count === 1 ? 'Subnet' : 'Subnets'));
    var totalFindings = (domain.findings.critical || 0) + (domain.findings.warning || 0) + (domain.findings.info || 0);
    metrics.appendChild(metric(totalFindings, 'Findings'));
    card.appendChild(metrics);

    var subnets = element('div', 'cops-net-subnets');
    (domain.subnets || []).forEach(function(subnet) { subnets.appendChild(subnetElement(subnet)); });
    card.appendChild(subnets);
    return card;
  }

  function renderFlow(model) {
    state.model = model;
    var root = document.getElementById('cops-net-flow-root');
    var domains = document.getElementById('cops-net-flow-domains');
    if (!root || !domains || !model) return;
    if (state.fingerprint === model.fingerprint && domains.children.length > 0) {
      applyFocus();
      scheduleConnectors();
      return;
    }

    var started = performance.now();
    var viewport = document.getElementById('cops-net-flow-viewport');
    var scrollLeft = viewport ? viewport.scrollLeft : 0;
    var scrollTop = viewport ? viewport.scrollTop : 0;
    state.fingerprint = model.fingerprint;
    state.nodes = {};
    root.textContent = '';
    var identity = element('div', 'cops-net-root-identity');
    identity.appendChild(element('div', 'cops-net-root-title', model.root.label));
    identity.appendChild(element('div', 'cops-net-root-subtitle', model.root.subtitle));
    root.appendChild(identity);
    if (Array.isArray(model.summary) && model.summary.length > 0) {
      var stats = element('div', 'cops-net-root-stats');
      model.summary.forEach(function(stat) {
        var s = element('div', 'cops-net-root-stat');
        s.appendChild(element('div', 'cops-net-root-stat-value', stat.value));
        s.appendChild(element('div', 'cops-net-root-stat-label', stat.label));
        stats.appendChild(s);
      });
      root.appendChild(stats);
    }
    domains.textContent = '';
    domains.style.setProperty('--cops-net-domain-count', Math.max(1, (model.domains || []).length));
    (model.domains || []).forEach(function(domain) { domains.appendChild(domainElement(domain)); });

    Object.keys(state.expanded).forEach(function(cidr) {
      if (state.expanded[cidr]) toggleSubnet(cidr, true);
    });
    applyScale();
    applyFocus();
    requestAnimationFrame(function() {
      drawConnectors();
      if (viewport) {
        viewport.scrollLeft = scrollLeft;
        viewport.scrollTop = scrollTop;
      }
      var elapsed = performance.now() - started;
      var status = document.getElementById('cops-net-flow-status');
      if (status) status.textContent = model.domains.length + ' network domains rendered in ' + elapsed.toFixed(1) + ' ms';
    });
  }

  function drawConnectors() {
    var stage = document.getElementById('cops-net-flow-stage');
    var svg = document.getElementById('cops-net-flow-connectors');
    var root = document.getElementById('cops-net-flow-root');
    if (!stage || !svg || !root) return;
    var stageRect = stage.getBoundingClientRect();
    var rootRect = root.getBoundingClientRect();
    if (stageRect.width === 0 || rootRect.width === 0 || rootRect.height === 0) return;
    var width = stage.scrollWidth;
    var height = stage.scrollHeight;
    svg.setAttribute('viewBox', '0 0 ' + width + ' ' + height);
    svg.setAttribute('width', width);
    svg.setAttribute('height', height);
    svg.textContent = '';
    var rootX = (rootRect.left - stageRect.left) / state.scale + rootRect.width / state.scale / 2;
    var rootY = (rootRect.bottom - stageRect.top) / state.scale;
    var cards = stage.querySelectorAll('.cops-net-flow-domain');
    var specs = [];
    Array.prototype.forEach.call(cards, function(card) {
      var rect = card.getBoundingClientRect();
      specs.push({
        x: (rect.left - stageRect.left) / state.scale + rect.width / state.scale / 2,
        y: (rect.top - stageRect.top) / state.scale,
        color: getComputedStyle(card).getPropertyValue('--cops-net-domain-color').trim() || '#8b949e'
      });
    });
    var fragment = document.createDocumentFragment();
    specs.forEach(function(spec) {
      var middle = rootY + Math.max(28, (spec.y - rootY) * 0.48);
      var path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
      path.setAttribute('d', 'M ' + rootX + ' ' + rootY + ' V ' + middle + ' H ' + spec.x + ' V ' + spec.y);
      path.setAttribute('stroke', spec.color);
      fragment.appendChild(path);
    });
    svg.appendChild(fragment);
  }

  function scheduleConnectors() {
    if (state.renderTimer) cancelAnimationFrame(state.renderTimer);
    state.renderTimer = requestAnimationFrame(drawConnectors);
  }

  function applyFocus() {
    var frame = document.getElementById('cops-net-flow-frame');
    if (!frame) return;
    var focus = state.focus || {active: false, domains: [], subnets: [], nodes: {}};
    frame.classList.toggle('cops-net-flow-filtering', focus.active === true);
    var domains = focus.domains || [];
    Array.prototype.forEach.call(frame.querySelectorAll('.cops-net-flow-domain'), function(card) {
      card.classList.toggle('cops-net-flow-match', !focus.active || domains.indexOf(card.dataset.domain) >= 0);
    });
    var subnets = focus.subnets || [];
    Array.prototype.forEach.call(frame.querySelectorAll('.cops-net-flow-subnet'), function(row) {
      row.classList.toggle('cops-net-flow-match', !focus.active || subnets.indexOf(row.dataset.cidr) >= 0);
    });
    var nodeMap = focus.nodes || {};
    Object.keys(nodeMap).forEach(function(cidr) {
      toggleSubnet(cidr, true);
    });
    var nodeIdSet = {};
    Object.keys(nodeMap).forEach(function(cidr) {
      (nodeMap[cidr] || []).forEach(function(id) { nodeIdSet[id] = true; });
    });
    // Lazy clusters mount their node rows on first open — open matching
    // clusters (and their hardware groups) before marking rows below.
    Array.prototype.forEach.call(frame.querySelectorAll('.cops-net-flow-cluster-group'), function(cluster) {
      var pending = cluster._copsNodes || [];
      var hit = false;
      for (var i = 0; i < pending.length; i++) { if (nodeIdSet[pending[i].id] === true) { hit = true; break; } }
      if (hit) {
        cluster.open = true;
        mountClusterRows(cluster);
        var hardware = cluster.closest('.cops-net-flow-hardware-group');
        if (hardware) hardware.open = true;
      }
    });
    Array.prototype.forEach.call(frame.querySelectorAll('.cops-net-flow-node'), function(row) {
      var matches = nodeIdSet[row.dataset.nodeId] === true;
      row.classList.toggle('cops-net-flow-node-match', matches);
      if (matches) {
        var cluster = row.closest('.cops-net-flow-cluster-group');
        var hardware = row.closest('.cops-net-flow-hardware-group');
        if (cluster) cluster.open = true;
        if (hardware) hardware.open = true;
      }
    });
  }

  function applyScale() {
    var stage = document.getElementById('cops-net-flow-stage');
    if (!stage) return;
    stage.style.transform = 'scale(' + state.scale + ')';
    stage.style.marginBottom = ((state.scale - 1) * stage.scrollHeight) + 'px';
    stage.style.marginRight = ((state.scale - 1) * stage.scrollWidth) + 'px';
    scheduleConnectors();
  }

  function zoom(factor) {
    state.scale = Math.max(0.8, Math.min(2.5, state.scale * factor));
    applyScale();
  }

  function fit() {
    var viewport = document.getElementById('cops-net-flow-viewport');
    var stage = document.getElementById('cops-net-flow-stage');
    if (!viewport || !stage) return;
    // The stage is responsive at scale 1. Fit is therefore a deterministic
    // reset that cannot accumulate transformed margins or widen the page.
    state.scale = 1;
    viewport.scrollLeft = 0;
    viewport.scrollTop = 0;
    applyScale();
  }

  function bindViewport() {
    var viewport = document.getElementById('cops-net-flow-viewport');
    if (!viewport || viewport.dataset.flowBound === 'true') return;
    viewport.dataset.flowBound = 'true';
    if (typeof ResizeObserver === 'function') {
      if (state.resizeObserver) state.resizeObserver.disconnect();
      state.resizeObserver = new ResizeObserver(scheduleConnectors);
      state.resizeObserver.observe(viewport);
      var stage = document.getElementById('cops-net-flow-stage');
      if (stage) state.resizeObserver.observe(stage);
    }
    viewport.addEventListener('wheel', function(event) {
      if (!event.ctrlKey && !event.metaKey) return;
      event.preventDefault();
      zoom(event.deltaY > 0 ? 0.9 : 1.1);
    }, {passive: false});
    viewport.addEventListener('pointerdown', function(event) {
      // Expansion rows use native <summary> controls. Never capture their
      // pointer for canvas panning or the click will not toggle <details>.
      if (event.button !== 0 || event.target.closest('button, summary, a, input, select, textarea')) return;
      state.drag = {x: event.clientX, y: event.clientY, left: viewport.scrollLeft, top: viewport.scrollTop};
      viewport.setPointerCapture(event.pointerId);
      viewport.classList.add('cops-net-flow-panning');
    });
    viewport.addEventListener('pointermove', function(event) {
      if (!state.drag) return;
      viewport.scrollLeft = state.drag.left - (event.clientX - state.drag.x);
      viewport.scrollTop = state.drag.top - (event.clientY - state.drag.y);
    });
    viewport.addEventListener('pointerup', function() {
      state.drag = null;
      viewport.classList.remove('cops-net-flow-panning');
    });
  }

  function sizeFrameToViewport() {
    var frame = document.getElementById('cops-net-flow-frame');
    if (!frame) return;
    var top = Math.max(0, frame.getBoundingClientRect().top);
    var available = Math.max(540, window.innerHeight - top - 12);
    frame.style.setProperty('--cops-net-flow-height', available + 'px');
  }

  function bindFlow() {
    // Shiny value events precede asynchronous renderUI DOM insertion. Watch
    // only this workspace output and bind each new frame exactly once.
    var output = document.getElementById('network_body');
    if (output && output !== state.mountOutput && typeof MutationObserver === 'function') {
      if (state.mountObserver) state.mountObserver.disconnect();
      state.mountOutput = output;
      state.mountObserver = new MutationObserver(function() {
        var mounted = document.getElementById('cops-net-flow-frame');
        if (mounted && mounted !== state.boundFrame) bindFlow();
      });
      state.mountObserver.observe(output, {childList: true, subtree: true});
    }
    var frame = document.getElementById('cops-net-flow-frame');
    if (!frame) return;
    state.boundFrame = frame;
    sizeFrameToViewport();
    bindViewport();
    if (state.model) renderFlow(state.model);
    else requestModel();
  }

  // Pull-based handshake: the server can flush cops:flow-model before this
  // lazy bundle registers its handler (the message is then dropped and the
  // frame would stay empty forever).  Once bound, ask for a re-send; the
  // server replies with the current payload (throttled — one ask per 1.5s).
  var lastModelAsk = 0;
  function requestModel() {
    if (typeof Shiny === 'undefined' || !Shiny.setInputValue) return;
    var now = Date.now();
    if (now - lastModelAsk < 1500) return;
    lastModelAsk = now;
    Shiny.setInputValue('cops_flow_model_request', String(now), {priority: 'event'});
  }

  if (typeof Shiny !== 'undefined' && Shiny.addCustomMessageHandler) {
    Shiny.addCustomMessageHandler('cops:flow-model', function(message) {
      state.model = message;
      if (!message) {
        state.fingerprint = null;
        state.nodes = {};
        var root = document.getElementById('cops-net-flow-root');
        var domains = document.getElementById('cops-net-flow-domains');
        var connectors = document.getElementById('cops-net-flow-connectors');
        var status = document.getElementById('cops-net-flow-status');
        if (root) root.textContent = '';
        if (domains) domains.textContent = '';
        if (connectors) connectors.textContent = '';
        if (status) status.textContent = '';
        return;
      }
      bindFlow();
    });
    Shiny.addCustomMessageHandler('cops:flow-nodes', function(message) {
      if (message.fingerprint && message.fingerprint !== state.fingerprint) return;
      state.nodes[message.cidr] = message.nodes || [];
      renderNodes(message.cidr);
    });
    Shiny.addCustomMessageHandler('cops:flow-focus', function(message) {
      state.focus = message || {active: false, domains: [], subnets: [], nodes: {}};
      applyFocus();
    });
  }

  $(document).on('shiny:value', function(event) {
    if (event && (event.name === 'network_infographic' || event.name === 'network_body' || event.name === 'main_app')) {
      requestAnimationFrame(bindFlow);
    }
  });
  $(document).on('shown.bs.tab', '#main_nav a[data-toggle="tab"], #network_tabs a[data-toggle="tab"]', function() {
    requestAnimationFrame(function() {
      bindFlow();
      requestAnimationFrame(scheduleConnectors);
    });
  });
  window.addEventListener('resize', function() {
    sizeFrameToViewport();
    scheduleConnectors();
  });
  window.copsFlowZoom = zoom;
  window.copsFlowFit = fit;
  // This bundle is deferred until first Network activation. Its tab/value
  // events can precede script arrival, so bind the current DOM as well.
  requestAnimationFrame(bindFlow);
})();

(function() {
  "use strict";

  var key = 'cops.navigation.v1';

  function readState() {
    try {
      return JSON.parse(window.localStorage.getItem(key) || '{}');
    } catch (error) {
      return {};
    }
  }

  function writeState(state) {
    try {
      window.localStorage.setItem(key, JSON.stringify(state));
    } catch (error) {
      return;
    }
  }

  function restoreOne(id, value) {
    if (!value) return true;
    var $tabs = $('#' + id);
    if (!$tabs.length) return false;
    var $target = $tabs.find('a[data-value="' + String(value).replace(/"/g, '\\"') + '"]');
    if (!$target.length) return false;
    if (!$target.parent().hasClass('active')) $target.tab('show');
    return true;
  }

  function restoreNavigation(attempt) {
    var saved = readState();
    // Retired main-nav values restore to their closest replacement.
    if (saved.main_nav === 'Reports') saved.main_nav = 'Config';
    // URL state wins over localStorage: cops-url-state.js already restored
    // (or will restore) the ?tab= value — the saved tab only fills in when
    // no tab param drove the restore.
    var mainReady = window.__copsUrlTabHandled === true ||
      restoreOne('main_nav', saved.main_nav);
    var networkReady = restoreOne('network_tabs', saved.network_tabs);
    attempt = attempt || 0;
    if ((!mainReady || !networkReady) && attempt < 20) {
      window.setTimeout(function() { restoreNavigation(attempt + 1); }, 50);
    }
  }

  $(document).on('shown.bs.tab', '#main_nav a[data-toggle="tab"], #network_tabs a[data-toggle="tab"]', function(event) {
    var $tabs = $(event.target).closest('.shiny-tab-input');
    var id = $tabs.attr('id');
    if (id !== 'main_nav' && id !== 'network_tabs') return;
    var saved = readState();
    saved[id] = $(event.target).attr('data-value');
    writeState(saved);
  });

  $(document).on('shiny:connected', function() {
    window.setTimeout(restoreNavigation, 50);
  });

  $(document).on('shiny:value', function(event) {
    if (event && (event.name === 'main_app' || event.name === 'network_main')) {
      window.setTimeout(restoreNavigation, 50);
    }
  });
})();
