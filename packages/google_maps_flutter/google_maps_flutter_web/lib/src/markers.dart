// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

part of '../google_maps_flutter_web.dart';

/// This class manages a set of [MarkerController]s associated to a [GoogleMapController].
///
/// * [LegacyMarkersController] implements the [MarkersController] for the
/// legacy [gmaps.Marker] class.
/// * [AdvancedMarkersController] implements the [MarkersController] for the
/// advanced [gmaps.AdvancedMarkerElement] class.
///
/// Type parameters:
/// * [T] - The marker type (e.g., [gmaps.Marker] or [gmaps.AdvancedMarkerElement])
/// * [O] - The options type used to configure the marker
///   (e.g., [gmaps.MarkerOptions] or [gmaps.AdvancedMarkerElementOptions])
///
/// [T] must extend [JSObject]. It's not specified in code because our mocking
/// framework does not support mocking JSObjects.
abstract class MarkersController<T extends Object, O> extends GeometryController {
  /// Initialize the cache. The [StreamController] comes from the [GoogleMapController], and is shared with other controllers.
  MarkersController({
    required StreamController<MapEvent<Object?>> stream,
    required this._clusterManagersController,
  }) : _streamController = stream,
       _markerIdToController = <MarkerId, MarkerController<T, O>>{};

  // A cache of [MarkerController]s indexed by their [MarkerId].
  final Map<MarkerId, MarkerController<T, O>> _markerIdToController;

  // A cache of the advanced marker content configuration indexed by [MarkerId].
  final Map<MarkerId, _AdvancedMarkerContentConfiguration> _contentConfigurationByMarkerId =
      <MarkerId, _AdvancedMarkerContentConfiguration>{};

  // The stream over which markers broadcast their events
  final StreamController<MapEvent<Object?>> _streamController;

  final ClusterManagersController<T> _clusterManagersController;

  /// Returns the cache of [MarkerController]s. Test only.
  @visibleForTesting
  Map<MarkerId, MarkerController<T, O>> get markers => _markerIdToController;

  /// Adds a set of [Marker] objects to the cache.
  ///
  /// Wraps each [Marker] into its corresponding [MarkerController].
  Future<void> addMarkers(Set<Marker> markersToAdd) async {
    final Map<ClusterManagerId?, List<Marker>> markersByClusters = markersToAdd.groupListsBy(
      (Marker marker) => marker.clusterManagerId,
    );

    for (final MapEntry<ClusterManagerId?, List<Marker>> entry in markersByClusters.entries) {
      final List<MarkerController<T, O>> markerControllers = await Future.wait(
        entry.value.map(_createMarker),
      );

      final ClusterManagerId? clusterManagerId = entry.key;
      if (clusterManagerId != null) {
        _clusterManagersController.addItems(
          clusterManagerId,
          markerControllers.map((controller) => controller.marker).whereType<T>().toList(),
        );
      } else {
        for (final controller in markerControllers) {
          controller.setMap(googleMap);
        }
      }
    }
  }

  Future<void> _addMarker(Marker marker) async {
    final MarkerController<T, O> controler = await _createMarker(marker);
    final ClusterManagerId? clusterManagerId = marker.clusterManagerId;

    if (clusterManagerId != null && controler.marker != null) {
      _clusterManagersController.addItem(clusterManagerId, controler.marker!);
    } else {
      controler.setMap(googleMap);
    }
  }

  Future<MarkerController<T, O>> _createMarker(Marker marker) async {
    final gmaps.InfoWindowOptions? infoWindowOptions = _infoWindowOptionsFromMarker(marker);
    gmaps.InfoWindow? gmInfoWindow;

    if (infoWindowOptions != null) {
      gmInfoWindow = gmaps.InfoWindow(infoWindowOptions);
      // Google Maps' JS SDK does not have a click event on the InfoWindow, so
      // we make one...
      if (infoWindowOptions.content != null && infoWindowOptions.content is web.HTMLElement) {
        final content = infoWindowOptions.content! as web.HTMLElement;

        content.onclick = (JSAny? _) {
          _onInfoWindowTap(marker.markerId);
        }.toJS;
      }
    }

    final MarkerController<T, O>? markerController = _markerIdToController[marker.markerId];
    final T? currentMarker = markerController?.marker;
    final O markerOptions = await _markerOptionsFromMarker(marker, currentMarker);
    final MarkerController<T, O> controller = await createMarkerController(
      marker,
      markerOptions,
      gmInfoWindow,
    );
    _markerIdToController[marker.markerId] = controller;
    _updateAdvancedMarkerContentConfiguration(marker);

    return controller;
  }

  /// Creates a [MarkerController] for the given [marker].
  ///
  /// [markerOptions] contains configuration that should be used to create
  /// a [gmaps.Marker] or [gmaps.AdvancedMarkerElement] object. [markersOptions]
  /// is either [gmaps.MarkerOptions] or [gmaps.AdvancedMarkerElementOptions].
  ///
  /// [gmInfoWindow] is marker's info window to show on tap.
  Future<MarkerController<T, O>> createMarkerController(
    Marker marker,
    O markerOptions,
    gmaps.InfoWindow? gmInfoWindow,
  );

  /// Updates a set of [Marker] objects with new options.
  Future<void> changeMarkers(Set<Marker> markersToChange) async {
    await Future.wait(markersToChange.map(_changeMarker));
  }

  Future<void> _changeMarker(Marker marker) async {
    final MarkerController<T, O>? markerController = _markerIdToController[marker.markerId];
    if (markerController != null) {
      final ClusterManagerId? oldClusterManagerId = markerController.clusterManagerId;
      final ClusterManagerId? newClusterManagerId = marker.clusterManagerId;

      if (oldClusterManagerId != newClusterManagerId) {
        // If clusterManagerId changes. Remove existing marker and create new one.
        _removeMarker(marker.markerId);
        await _addMarker(marker);
      } else {
        final _AdvancedMarkerContentConfiguration? previousContentConfiguration =
            _contentConfigurationByMarkerId[marker.markerId];
        final bool isAdvancedMarkerContentUpdateRequired = _isAdvancedMarkerContentUpdateRequired(
          marker,
          previousContentConfiguration,
        );
        final O markerOptions = await _markerOptionsFromMarker(
          marker,
          markerController.marker,
          isAdvancedMarkerContentUpdateRequired: isAdvancedMarkerContentUpdateRequired,
        );
        // Race guard: removeMarkers (or a remove+re-add) may have run during
        // the await, leaving this controller stale.
        if (_markerIdToController[marker.markerId] != markerController) {
          return;
        }
        final gmaps.InfoWindowOptions? infoWindow = _infoWindowOptionsFromMarker(marker);
        final infoWindowContent = infoWindow?.content as web.HTMLElement?;
        if (markerController is AdvancedMarkerController) {
          (markerController as AdvancedMarkerController)._update(
            markerOptions as gmaps.AdvancedMarkerElementOptions,
            isContentUpdateRequired: isAdvancedMarkerContentUpdateRequired,
            newInfoWindowContent: infoWindowContent,
          );
        } else {
          markerController.update(markerOptions, newInfoWindowContent: infoWindowContent);
        }
        _updateAdvancedMarkerContentConfiguration(marker);
      }
    }
  }

  void _updateAdvancedMarkerContentConfiguration(Marker marker) {
    if (marker is AdvancedMarker) {
      _contentConfigurationByMarkerId[marker.markerId] =
          _AdvancedMarkerContentConfiguration.fromMarker(marker);
    } else {
      _contentConfigurationByMarkerId.remove(marker.markerId);
    }
  }

  /// Removes a set of [MarkerId]s from the cache.
  void removeMarkers(Set<MarkerId> markerIdsToRemove) {
    final List<MapEntry<MarkerId, MarkerController<T, O>?>> markersControllers = markerIdsToRemove
        .map(
          (MarkerId markerId) => MapEntry<MarkerId, MarkerController<T, O>?>(
            markerId,
            _markerIdToController[markerId],
          ),
        )
        .toList();

    final Map<ClusterManagerId?, List<T>> controllersByCluster = markersControllers
        .groupListsBy(
          (MapEntry<MarkerId, MarkerController<T, O>?> markerControler) =>
              markerControler.value?._clusterManagerId,
        )
        .map(
          (ClusterManagerId? key, List<MapEntry<MarkerId, MarkerController<T, O>?>> value) =>
              MapEntry<ClusterManagerId?, List<T>>(
                key,
                value
                    .map((MapEntry<MarkerId, MarkerController<T, O>?> x) => x.value?.marker)
                    .whereType<T>()
                    .toList(),
              ),
        );

    for (final MapEntry<ClusterManagerId?, List<T>> entry in controllersByCluster.entries) {
      if (entry.key != null) {
        _clusterManagersController.removeItems(entry.key!, entry.value);
      }
    }

    for (final markerController in markersControllers) {
      markerController.value?.remove();
      _markerIdToController.remove(markerController.key);
      _contentConfigurationByMarkerId.remove(markerController.key);
    }
  }

  void _removeMarker(MarkerId markerId) {
    final MarkerController<T, O>? markerController = _markerIdToController[markerId];
    if (markerController?.clusterManagerId != null) {
      _clusterManagersController.removeItem(
        markerController!.clusterManagerId!,
        markerController.marker,
      );
    }
    markerController?.remove();
    _markerIdToController.remove(markerId);
    _contentConfigurationByMarkerId.remove(markerId);
  }

  // InfoWindow...

  /// Shows the [InfoWindow] of a [MarkerId].
  ///
  /// See also [hideMarkerInfoWindow] and [isInfoWindowShown].
  void showMarkerInfoWindow(MarkerId markerId) {
    _hideAllMarkerInfoWindow();
    final MarkerController<T, O>? markerController = _markerIdToController[markerId];
    markerController?.showInfoWindow();
  }

  /// Hides the [InfoWindow] of a [MarkerId].
  ///
  /// See also [showMarkerInfoWindow] and [isInfoWindowShown].
  void hideMarkerInfoWindow(MarkerId markerId) {
    final MarkerController<T, O>? markerController = _markerIdToController[markerId];
    markerController?.hideInfoWindow();
  }

  /// Returns whether or not the [InfoWindow] of a [MarkerId] is shown.
  ///
  /// See also [showMarkerInfoWindow] and [hideMarkerInfoWindow].
  bool isInfoWindowShown(MarkerId markerId) {
    final MarkerController<T, O>? markerController = _markerIdToController[markerId];
    return markerController?.infoWindowShown ?? false;
  }

  // Handle internal events

  bool _onMarkerTap(MarkerId markerId) {
    // Have you ended here on your debugging? Is this wrong?
    // Comment here: https://github.com/flutter/flutter/issues/64084
    _streamController.add(MarkerTapEvent(mapId, markerId));
    return _markerIdToController[markerId]?.consumeTapEvents ?? false;
  }

  void _onInfoWindowTap(MarkerId markerId) {
    _streamController.add(InfoWindowTapEvent(mapId, markerId));
  }

  void _onMarkerDragStart(MarkerId markerId, gmaps.LatLng latLng) {
    _streamController.add(MarkerDragStartEvent(mapId, gmLatLngToLatLng(latLng), markerId));
  }

  void _onMarkerDrag(MarkerId markerId, gmaps.LatLng latLng) {
    _streamController.add(MarkerDragEvent(mapId, gmLatLngToLatLng(latLng), markerId));
  }

  void _onMarkerDragEnd(MarkerId markerId, gmaps.LatLng latLng) {
    _streamController.add(MarkerDragEndEvent(mapId, gmLatLngToLatLng(latLng), markerId));
  }

  void _onMarkerEnter(MarkerId markerId) {
    _streamController.add(MarkerEnterEvent(mapId, markerId));
  }

  void _onMarkerExit(MarkerId markerId) {
    _streamController.add(MarkerExitEvent(mapId, markerId));
  }

  void _hideAllMarkerInfoWindow() {
    _markerIdToController.values
        .where((MarkerController<T, O>? controller) => controller?.infoWindowShown ?? false)
        .forEach((MarkerController<T, O> controller) {
          controller.hideInfoWindow();
        });
  }
}

/// A [MarkersController] for the legacy [gmaps.Marker] class.
class LegacyMarkersController extends MarkersController<gmaps.Marker, gmaps.MarkerOptions> {
  /// Initialize the markers controller for the legacy [gmaps.Marker] class.
  LegacyMarkersController({required super.stream, required super.clusterManagersController});

  @override
  Future<LegacyMarkerController> createMarkerController(
    Marker marker,
    gmaps.MarkerOptions markerOptions,
    gmaps.InfoWindow? gmInfoWindow,
  ) async {
    final gmMarker = gmaps.Marker(markerOptions);
    gmMarker.set('markerId', marker.markerId.value.toJS);

    return LegacyMarkerController(
      marker: gmMarker,
      clusterManagerId: marker.clusterManagerId,
      infoWindow: gmInfoWindow,
      consumeTapEvents: marker.consumeTapEvents,
      onTap: () {
        showMarkerInfoWindow(marker.markerId);
        _onMarkerTap(marker.markerId);
      },
      onDragStart: (gmaps.LatLng latLng) {
        _onMarkerDragStart(marker.markerId, latLng);
      },
      onDrag: (gmaps.LatLng latLng) {
        _onMarkerDrag(marker.markerId, latLng);
      },
      onDragEnd: (gmaps.LatLng latLng) {
        _onMarkerDragEnd(marker.markerId, latLng);
      },
      onEnter: () {
        _onMarkerEnter(marker.markerId);
      },
      onExit: () {
        _onMarkerExit(marker.markerId);
      },
    );
  }
}

/// A [MarkersController] for the advanced [gmaps.AdvancedMarkerElement] class.
class AdvancedMarkersController
    extends MarkersController<gmaps.AdvancedMarkerElement, gmaps.AdvancedMarkerElementOptions> {
  /// Initialize the markers controller for advanced markers
  /// ([gmaps.AdvancedMarkerElement]).
  AdvancedMarkersController({required super.stream, required super.clusterManagersController});

  // Per-map zoom-tier bookkeeping. We register one zoom_changed listener at
  // most per map, and walk the bindings to refresh the active tier class on
  // each wrapper element. Bindings are keyed by MarkerId so they survive
  // marker `update()` calls that replace the content node.
  final Map<MarkerId, _ZoomTierBinding> _tierBindings =
      <MarkerId, _ZoomTierBinding>{};
  StreamSubscription<void>? _zoomSub;

  // Last-applied DOM-affecting snapshot per marker. When a `changeMarkers`
  // call produces an equal snapshot, we skip rebuilding the wrapper element
  // entirely — which both avoids DOM thrash and ensures the user-supplied
  // `customize` closure does not refire on no-op updates. Other Marker fields
  // (position, zIndex, draggable, etc.) still update normally in that path.
  final Map<MarkerId, _AdvSnapshot> _lastSnapshot = <MarkerId, _AdvSnapshot>{};

  // Portal bookkeeping. One DOM node per marker that carries a [WebMarkerPortal],
  // mounted on `document.body` (or the browser top layer via the Popover API
  // when available). Positions are synced from the marker wrapper's
  // viewport rect via four CSS custom properties — see `_syncPortal`.
  final Map<MarkerId, _PortalBinding> _portals = <MarkerId, _PortalBinding>{};
  StreamSubscription<void>? _portalBoundsSub;
  StreamSubscription<void>? _portalZoomSub;
  JSFunction? _portalResizeListener;

  void _bindTier(Marker marker, {gmaps.AdvancedMarkerElement? element}) {
    if (marker is! AdvancedMarker) {
      return;
    }
    final WebMarkerOverlay? overlay = marker.webOverlay;
    final List<WebZoomTier>? tiers = overlay?.zoomTiers;
    if (overlay == null || tiers == null || tiers.isEmpty) {
      _tierBindings.remove(marker.markerId);
      return;
    }
    final sorted = List<WebZoomTier>.of(tiers)
      ..sort((a, b) => b.minZoom.compareTo(a.minZoom));
    _tierBindings[marker.markerId] = _ZoomTierBinding(
      baseClassName: overlay.className ?? '',
      tiers: sorted,
    );
    _ensureZoomListener();
    _applyTier(marker.markerId, element: element);
  }

  void _ensureZoomListener() {
    if (_zoomSub != null) {
      return;
    }
    _zoomSub = googleMap.onZoomChanged.listen((_) => _applyAllTiers());
  }

  void _applyAllTiers() {
    for (final MarkerId id in _tierBindings.keys.toList()) {
      _applyTier(id);
    }
  }

  void _applyTier(MarkerId id, {gmaps.AdvancedMarkerElement? element}) {
    final _ZoomTierBinding? binding = _tierBindings[id];
    final gmaps.AdvancedMarkerElement? marker =
        element ?? _markerIdToController[id]?.marker;
    if (binding == null || marker == null) {
      return;
    }
    final web.Node? content = marker.content;
    if (content == null || !content.isA<web.HTMLElement>()) {
      return;
    }
    // When anchorPx is set, [content] is a zero-sized host; the styled
    // wrapper lives one level down. Walk to the element tagged
    // `data-fd-wrapper`.
    final web.HTMLElement root = content as web.HTMLElement;
    web.HTMLElement wrapper = root;
    if (!root.hasAttribute('data-fd-wrapper')) {
      final web.Element? inner = root.querySelector('[data-fd-wrapper]');
      if (inner == null || !inner.isA<web.HTMLElement>()) {
        return;
      }
      wrapper = inner as web.HTMLElement;
    }
    final double zoom = googleMap.isZoomDefined() ? googleMap.zoom.toDouble() : 0;
    String tierClass = '';
    for (final WebZoomTier tier in binding.tiers) {
      if (zoom >= tier.minZoom) {
        tierClass = tier.className;
        break;
      }
    }
    final String base = binding.baseClassName;
    wrapper.className = tierClass.isEmpty ? base : '$base $tierClass'.trim();
  }

  void _disposeTierBinding(MarkerId id) {
    _tierBindings.remove(id);
    if (_tierBindings.isEmpty) {
      _zoomSub?.cancel();
      _zoomSub = null;
    }
  }

  // ---- Portal lifecycle ---------------------------------------------------

  /// Reconciles the portal node for [marker] against [newPortal]. Mounts,
  /// remounts, or removes as needed. Called from `createMarkerController`
  /// and from the change path after a snapshot diff fires.
  void _reconcilePortal(AdvancedMarker marker, WebMarkerPortal? newPortal,
      {gmaps.AdvancedMarkerElement? element}) {
    final _PortalBinding? existing = _portals[marker.markerId];
    if (newPortal == null) {
      if (existing != null) {
        _unmountPortal(marker.markerId);
      }
      return;
    }
    final gmaps.AdvancedMarkerElement? gm =
        element ?? _markerIdToController[marker.markerId]?.marker;
    if (gm == null) {
      return;
    }
    if (existing == null) {
      _mountPortal(marker.markerId, newPortal, gm);
      return;
    }
    if (existing.config == newPortal) {
      // Same config — keep DOM node, just resync position in case the
      // marker moved.
      _syncPortal(marker.markerId);
      return;
    }
    // Config differs — easiest is to tear down and remount. Could diff
    // individual fields but portals are infrequent and HTML rebuilds are
    // cheap.
    _unmountPortal(marker.markerId);
    _mountPortal(marker.markerId, newPortal, gm);
  }

  void _mountPortal(
    MarkerId id,
    WebMarkerPortal portal,
    gmaps.AdvancedMarkerElement markerElement,
  ) {
    final el = web.document.createElement('div') as web.HTMLDivElement
      ..innerHTML = portal.html.toJS
      ..style.position = 'fixed'
      ..style.margin = '0'
      ..style.pointerEvents = 'auto'
      ..setAttribute('data-fd-portal', id.value);
    if (portal.className != null && portal.className!.isNotEmpty) {
      el.className = portal.className!;
    }
    bool inTopLayer = false;
    if (portal.useTopLayer) {
      final JSObject js = el as JSObject;
      if (js.hasProperty('showPopover'.toJS).toDart) {
        el.setAttribute('popover', 'manual');
        web.document.body!.append(el);
        try {
          js.callMethod('showPopover'.toJS);
          inTopLayer = true;
        } catch (_) {
          // Some browsers may throw if the element isn't attached or another
          // popover blocks. Fall through to the non-top-layer path below.
        }
      }
    }
    if (!inTopLayer) {
      // Plain document.body mount — top layer not available or not requested.
      web.document.body!.append(el);
      // Ensure a generous z-index so the portal sits above standard UI.
      el.style.zIndex = '99999';
    }
    _portals[id] = _PortalBinding(
      element: el,
      markerElement: markerElement,
      config: portal,
      inTopLayer: inTopLayer,
    );
    _syncPortal(id);
    _ensurePortalSubs();
    portal.customize?.call(el);
    // The popup may not have laid out yet on the first synchronous sync —
    // its `getBoundingClientRect()` returns 0×0, so placement math falls
    // back to the marker position. Schedule a second sync on the next
    // animation frame to pick up real dimensions.
    web.window.requestAnimationFrame((double _) {
      if (_portals.containsKey(id)) {
        _syncPortal(id);
      }
    }.toJS);
  }

  void _unmountPortal(MarkerId id) {
    final binding = _portals.remove(id);
    if (binding == null) {
      return;
    }
    if (binding.inTopLayer) {
      final JSObject js = binding.element as JSObject;
      if (js.hasProperty('hidePopover'.toJS).toDart) {
        try {
          js.callMethod('hidePopover'.toJS);
        } catch (_) {
          // Already hidden / detached — ignore.
        }
      }
    }
    binding.element.remove();
    if (_portals.isEmpty) {
      _portalBoundsSub?.cancel();
      _portalBoundsSub = null;
      _portalZoomSub?.cancel();
      _portalZoomSub = null;
      if (_portalResizeListener != null) {
        web.window.removeEventListener('resize', _portalResizeListener);
        _portalResizeListener = null;
      }
    }
  }

  void _ensurePortalSubs() {
    _portalBoundsSub ??= googleMap.onBoundsChanged.listen((_) {
      _syncAllPortals();
    });
    _portalZoomSub ??= googleMap.onZoomChanged.listen((_) {
      _syncAllPortals();
    });
    _portalResizeListener ??= ((web.Event _) {
      _syncAllPortals();
    }).toJS;
    web.window.addEventListener('resize', _portalResizeListener);
  }

  void _syncAllPortals() {
    for (final MarkerId id in _portals.keys.toList()) {
      _syncPortal(id);
    }
  }

  void _syncPortal(MarkerId id) {
    final binding = _portals[id];
    if (binding == null) {
      return;
    }
    // Walk to the styled wrapper inside the marker host (handles anchorPx
    // mode where the host is zero-sized and the wrapper lives one level down).
    final web.Node? content = binding.markerElement.content;
    if (content == null || !content.isA<web.HTMLElement>()) {
      return;
    }
    final web.HTMLElement root = content as web.HTMLElement;
    web.HTMLElement wrapper = root;
    if (!root.hasAttribute('data-fd-wrapper')) {
      final web.Element? inner = root.querySelector('[data-fd-wrapper]');
      if (inner != null && inner.isA<web.HTMLElement>()) {
        wrapper = inner as web.HTMLElement;
      }
    }
    final web.DOMRect mr = wrapper.getBoundingClientRect();
    final web.HTMLDivElement el = binding.element;
    final WebMarkerPortal cfg = binding.config;

    // Low-level marker rect — apps may use these directly if they want a
    // hand-rolled layout.
    el.style.setProperty('--fd-marker-x', '${mr.left}px');
    el.style.setProperty('--fd-marker-y', '${mr.top}px');
    el.style.setProperty('--fd-marker-w', '${mr.width}px');
    el.style.setProperty('--fd-marker-h', '${mr.height}px');

    final double vw = web.window.innerWidth.toDouble();
    final double vh = web.window.innerHeight.toDouble();
    el.style.setProperty('--fd-viewport-w', '${vw}px');
    el.style.setProperty('--fd-viewport-h', '${vh}px');

    // Popup intrinsic size. On the very first sync the popup may not have
    // laid out yet — `getBoundingClientRect` returns 0×0. The mount path
    // queues a follow-up rAF sync that picks up the real dimensions.
    final web.DOMRect pr = el.getBoundingClientRect();
    final double pw = pr.width;
    final double ph = pr.height;
    el.style.setProperty('--fd-popup-w', '${pw}px');
    el.style.setProperty('--fd-popup-h', '${ph}px');

    // Pick effective placement. `auto` flips between above/below/left/right
    // based on which side has the most room for the popup. The other four
    // values are honoured as-is (but still clamped to the viewport).
    WebMarkerPortalPlacement effective;
    switch (cfg.placement) {
      case WebMarkerPortalPlacement.auto:
        final double roomAbove = mr.top;
        final double roomBelow = vh - mr.bottom;
        final double roomLeft = mr.left;
        final double roomRight = vw - mr.right;
        if (roomAbove >= ph + cfg.offset || roomBelow >= ph + cfg.offset) {
          effective = roomAbove >= roomBelow
              ? WebMarkerPortalPlacement.above
              : WebMarkerPortalPlacement.below;
        } else {
          effective = roomLeft >= roomRight
              ? WebMarkerPortalPlacement.left
              : WebMarkerPortalPlacement.right;
        }
      case WebMarkerPortalPlacement.above:
      case WebMarkerPortalPlacement.below:
      case WebMarkerPortalPlacement.left:
      case WebMarkerPortalPlacement.right:
        effective = cfg.placement;
    }
    el.setAttribute('data-fd-placement', effective.name);

    // Compute popup top-left.
    double left;
    double top;
    switch (effective) {
      case WebMarkerPortalPlacement.above:
        left = mr.left + mr.width / 2 - pw / 2;
        top = mr.top - ph - cfg.offset;
      case WebMarkerPortalPlacement.below:
        left = mr.left + mr.width / 2 - pw / 2;
        top = mr.bottom + cfg.offset;
      case WebMarkerPortalPlacement.left:
        left = mr.left - pw - cfg.offset;
        top = mr.top + mr.height / 2 - ph / 2;
      case WebMarkerPortalPlacement.right:
        left = mr.right + cfg.offset;
        top = mr.top + mr.height / 2 - ph / 2;
      case WebMarkerPortalPlacement.auto:
        // Resolved above.
        left = mr.left;
        top = mr.top;
    }

    // Clamp inside viewport with the configured margin.
    final double m = cfg.viewportMargin;
    if (pw + m * 2 <= vw) {
      left = left.clamp(m, vw - pw - m);
    }
    if (ph + m * 2 <= vh) {
      top = top.clamp(m, vh - ph - m);
    }

    el.style.setProperty('--fd-popup-left', '${left}px');
    el.style.setProperty('--fd-popup-top', '${top}px');
  }

  @override
  Future<AdvancedMarkerController> createMarkerController(
    Marker marker,
    gmaps.AdvancedMarkerElementOptions markerOptions,
    gmaps.InfoWindow? gmInfoWindow,
  ) async {
    assert(marker is AdvancedMarker, 'Marker must be an AdvancedMarker.');

    final gmMarker = gmaps.AdvancedMarkerElement(markerOptions);
    _copyAdvancedMarkerOptionsAnchor(gmMarker, markerOptions);
    gmMarker.setAttribute('id', marker.markerId.value);

    final controller = AdvancedMarkerController(
      marker: gmMarker,
      clusterManagerId: marker.clusterManagerId,
      infoWindow: gmInfoWindow,
      consumeTapEvents: marker.consumeTapEvents,
      onTap: () {
        showMarkerInfoWindow(marker.markerId);
        _onMarkerTap(marker.markerId);
      },
      onDragStart: (gmaps.LatLng latLng) {
        _onMarkerDragStart(marker.markerId, latLng);
      },
      onDrag: (gmaps.LatLng latLng) {
        _onMarkerDrag(marker.markerId, latLng);
      },
      onDragEnd: (gmaps.LatLng latLng) {
        _onMarkerDragEnd(marker.markerId, latLng);
      },
      onEnter: () {
        _onMarkerEnter(marker.markerId);
      },
      onExit: () {
        _onMarkerExit(marker.markerId);
      },
    );
    _bindTier(marker, element: gmMarker);
    final AdvancedMarker am = marker as AdvancedMarker;
    _lastSnapshot[marker.markerId] = _AdvSnapshot.of(am);
    _reconcilePortal(am, am.webOverlay?.portal, element: gmMarker);
    return controller;
  }

  @override
  Future<void> changeMarkers(Set<Marker> markersToChange) async {
    await super.changeMarkers(markersToChange);
    for (final Marker marker in markersToChange) {
      _bindTier(marker);
    }
  }

  @override
  Future<void> _changeMarker(Marker marker) async {
    if (marker is! AdvancedMarker) {
      return super._changeMarker(marker);
    }
    final MarkerController<gmaps.AdvancedMarkerElement,
            gmaps.AdvancedMarkerElementOptions>? ctrl =
        _markerIdToController[marker.markerId];
    if (ctrl == null) {
      return;
    }
    // Cluster reassignment forces a remove+re-add inside super; let it run
    // and let `createMarkerController` repopulate the snapshot.
    if (ctrl.clusterManagerId != marker.clusterManagerId) {
      _lastSnapshot.remove(marker.markerId);
      await super._changeMarker(marker);
      return;
    }
    final _AdvSnapshot next = _AdvSnapshot.of(marker);
    final _AdvSnapshot? prev = _lastSnapshot[marker.markerId];
    if (prev != null && prev == next) {
      // No DOM-affecting change — update non-DOM fields inline, skip wrapper
      // rebuild and `customize` invocation.
      final gmaps.AdvancedMarkerElement? gm = ctrl.marker;
      if (gm != null) {
        gm.position = gmaps.LatLng(
          marker.position.latitude,
          marker.position.longitude,
        );
        gm.zIndex = marker.zIndex;
        gm.gmpDraggable = marker.draggable;
        gm.title = sanitizeHtml(marker.infoWindow.title ?? '');
        gm.collisionBehavior =
            _markerCollisionBehaviorToGmCollisionBehavior(
          marker.collisionBehavior,
        );
        // InfoWindow content lives outside the snapshot — always refresh.
        final gmaps.InfoWindowOptions? infoWindow =
            _infoWindowOptionsFromMarker(marker);
        final web.HTMLElement? newInfoWindowContent =
            infoWindow?.content as web.HTMLElement?;
        if (newInfoWindowContent != null) {
          (ctrl as AdvancedMarkerController)
              ._updateInfoWindowContent(newInfoWindowContent);
        }
        // Marker may have shifted position without changing the wrapper.
        // Resync any active portal so it tracks the new screen location.
        if (_portals.containsKey(marker.markerId)) {
          _syncPortal(marker.markerId);
        }
      }
      return;
    }
    await super._changeMarker(marker);
    // Race guard: removeMarkers may have run during the await — don't
    // reinstate snapshot/portal bookkeeping for a marker that's already gone.
    if (_markerIdToController[marker.markerId] != ctrl) {
      return;
    }
    _lastSnapshot[marker.markerId] = next;
    _reconcilePortal(marker, marker.webOverlay?.portal);
  }

  @override
  void removeMarkers(Set<MarkerId> markerIdsToRemove) {
    for (final MarkerId id in markerIdsToRemove) {
      _disposeTierBinding(id);
      _lastSnapshot.remove(id);
      _unmountPortal(id);
    }
    super.removeMarkers(markerIdsToRemove);
  }
}

class _ZoomTierBinding {
  _ZoomTierBinding({required this.baseClassName, required this.tiers});

  final String baseClassName;
  // Sorted descending by minZoom — first match wins in [_applyTier].
  final List<WebZoomTier> tiers;
}

/// Live state for a mounted [WebMarkerPortal]. Kept alongside the marker so
/// position sync can find the right wrapper on every camera event.
class _PortalBinding {
  _PortalBinding({
    required this.element,
    required this.markerElement,
    required this.config,
    required this.inTopLayer,
  });

  final web.HTMLDivElement element;
  final gmaps.AdvancedMarkerElement markerElement;
  final WebMarkerPortal config;
  final bool inTopLayer;
}

/// Snapshot of the DOM-affecting inputs to `_buildAdvancedMarkerContent`.
/// Used to short-circuit no-op `changeMarkers` calls so that the wrapper
/// element is preserved and the user `customize` closure does not refire.
///
/// `icon` is compared by identity rather than `==`: building a bitmap is
/// async and side-effectful, so we only consider it "unchanged" when the
/// caller literally reused the same `BitmapDescriptor` instance.
@immutable
class _AdvSnapshot {
  const _AdvSnapshot({
    required this.overlay,
    required this.anchorPx,
    required this.icon,
  });

  factory _AdvSnapshot.of(AdvancedMarker marker) => _AdvSnapshot(
        overlay: marker.webOverlay,
        anchorPx: marker.anchorPx,
        icon: marker.icon,
      );

  final WebMarkerOverlay? overlay;
  final Offset? anchorPx;
  final BitmapDescriptor icon;

  @override
  bool operator ==(Object other) =>
      other is _AdvSnapshot &&
      other.overlay == overlay &&
      other.anchorPx == anchorPx &&
      identical(other.icon, icon);

  @override
  int get hashCode =>
      Object.hash(overlay, anchorPx, identityHashCode(icon));
}
