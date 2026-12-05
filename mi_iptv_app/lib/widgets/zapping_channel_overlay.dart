import 'dart:ui'; // REQUERIDO PARA EL EFECTO BLUR ESTÉTICO
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/epg_service.dart';
import '../services/dvr_recording_service.dart';
import '../services/player_settings_service.dart';
import 'advanced_player_settings_sheet.dart';

class ZappingChannelOverlay extends StatefulWidget {
  final dynamic channel;
  final int channelIndex;
  final int totalChannels;
  final bool isPlaying;
  final bool isFullScreen;
  final bool isBehindLive;
  final bool isPlayingDvrRecording;
  final String? dvrRecordingTitle;
  final VoidCallback onPlayPause;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final VoidCallback? onOpenEpg;
  final VoidCallback? onSearch;
  final VoidCallback? onToggleFullScreen;
  final VoidCallback? onRewind15s;
  final VoidCallback? onForward15s;
  final VoidCallback? onJumpToLive;
  final VoidCallback? onToggleRecord;
  final bool isFavorite;
  final VoidCallback? onToggleFavorite;
  final VoidCallback? onOpenChannelList;
  final bool autoFocusControls;
  final VoidCallback? onUserInteraction;
  final VoidCallback? onClose;
  final bool isChatOpen;
  final VoidCallback? onToggleChat;
  final Stream<Duration>? positionStream;
  final Stream<Duration>? durationStream;
  final Duration initialPosition;
  final Duration initialDuration;
  final ValueChanged<Duration>? onSeek;

   const ZappingChannelOverlay({
    super.key,
    required this.channel,
    this.channelIndex = 0,
    this.totalChannels = 0,
    required this.isPlaying,
    this.isFullScreen = false,
    this.isBehindLive = false,
    this.isPlayingDvrRecording = false,
    this.dvrRecordingTitle,
    required this.onPlayPause,
    required this.onNext,
    required this.onPrevious,
    this.onOpenEpg,
    this.onSearch,
    this.onToggleFullScreen,
    this.onRewind15s,
    this.onForward15s,
    this.onJumpToLive,
    this.onToggleRecord,
    this.isFavorite = false,
    this.onToggleFavorite,
    this.onOpenChannelList,
    this.autoFocusControls = false,
    this.onUserInteraction,
    this.onClose,
    this.isChatOpen = false,
    this.onToggleChat,
    this.positionStream,
    this.durationStream,
    this.initialPosition = Duration.zero,
    this.initialDuration = Duration.zero,
    this.onSeek,
  });

  @override
  State<ZappingChannelOverlay> createState() => _ZappingChannelOverlayState();
}

class _ZappingChannelOverlayState extends State<ZappingChannelOverlay>
    with SingleTickerProviderStateMixin {
  late AnimationController _pulseController;
  final FocusNode _playPauseFocusNode = FocusNode();
  bool _isManuallyBehindLive = false;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);

    if (widget.autoFocusControls) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _playPauseFocusNode.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(ZappingChannelOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.autoFocusControls && widget.autoFocusControls) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _playPauseFocusNode.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _playPauseFocusNode.dispose();
    _pulseController.dispose();
    super.dispose();
  }
bool get _isVodContent {
    try {
      if (widget.channel.isMovie == true || widget.channel.isSeries == true) {
        return true;
      }
      if (widget.channel.isLive == false) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  String _formatDuration(Duration d) {
    final totalSeconds = d.inSeconds < 0 ? 0 : d.inSeconds;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  String _getChannelName() {
    try {
      if (widget.channel.name != null &&
          widget.channel.name.toString().isNotEmpty) {
        return widget.channel.name.toString();
      }
    } catch (_) {}
    return 'Canal en Vivo';
  }

  String _getGroupCategory() {
    try {
      if (widget.channel.groupCategory != null &&
          widget.channel.groupCategory.toString().isNotEmpty) {
        return widget.channel.groupCategory.toString();
      }
    } catch (_) {}
    return 'General';
  }

  String _getLogoUrl() {
    try {
      if (widget.channel.logoUrl != null) {
        return widget.channel.logoUrl.toString();
      }
    } catch (_) {}
    return '';
  }

  String _getResolution() {
    try {
      if (widget.channel.resolution != null &&
          widget.channel.resolution.toString().isNotEmpty) {
        return widget.channel.resolution.toString();
      }
    } catch (_) {}
    return 'FHD';
  }

  String _getCcShortBadge(String subSetting) {
    final lower = subSetting.toLowerCase();
    if (lower == 'desactivado' || lower.isEmpty) return 'CC';
    if (lower.contains('espa')) return 'CC • ES';
    if (lower.contains('ingl') || lower.contains('eng')) return 'CC • EN';
    if (lower.contains('port')) return 'CC • PT';
    if (lower.contains('fran')) return 'CC • FR';
    if (lower.contains('ital')) return 'CC • IT';
    if (lower.contains('alem')) return 'CC • DE';
    return 'CC • ON';
  }

  @override
  Widget build(BuildContext context) {
    final channelNumber = (widget.channelIndex + 1).toString().padLeft(3, '0');
    final channelName = _getChannelName();
    final groupCat = _getGroupCategory();
    final logoUrl = _getLogoUrl();
    final resolution = _getResolution();

    return ValueListenableBuilder<int>(
      valueListenable: EpgService.epgUpdateNotifier,
      builder: (context, _, __) {
        final currentProg = EpgService.getCurrentProgram(channelName, groupCat);
        final nextProg = EpgService.getNextProgram(channelName, groupCat);
        final isSyncing = EpgService.isChannelSyncing(channelName);

        return Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.only(left: 8, right: 8, bottom: 6),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                child: Focus(
                  canRequestFocus: false,
                  onKeyEvent: (node, event) {
                    if (event is KeyDownEvent) {
                      widget.onUserInteraction?.call();
                      final key = event.logicalKey;
                      if (key == LogicalKeyboardKey.channelUp ||
                          key == LogicalKeyboardKey.pageUp) {
                        widget.onNext();
                        setState(() => _isManuallyBehindLive = false);
                        return KeyEventResult.handled;
                      }
                      if (key == LogicalKeyboardKey.channelDown ||
                          key == LogicalKeyboardKey.pageDown) {
                        widget.onPrevious();
                        setState(() => _isManuallyBehindLive = false);
                        return KeyEventResult.handled;
                      }
                      if (key == LogicalKeyboardKey.arrowUp ||
                          key == LogicalKeyboardKey.escape ||
                          key == LogicalKeyboardKey.goBack) {
                        widget.onClose?.call();
                        return KeyEventResult.handled;
                      }
                    }
                    return KeyEventResult.ignored;
                  },
                  child: FocusTraversalGroup(
                    policy: WidgetOrderTraversalPolicy(),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFF090D16).withOpacity(0.65),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: const Color(0xFF00E5FF).withOpacity(0.20),
                          width: 1,
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Fila 1: Número CH, Logo, Nombre del Canal y Controles Principales
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color:
                                      const Color(0xFF00E5FF).withOpacity(0.15),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color:
                                        const Color(0xFF00E5FF).withOpacity(0.5),
                                    width: 0.8,
                                  ),
                                ),
                                child: Text(
                                  widget.isPlayingDvrRecording
                                      ? 'DVR'
                                      : 'CH $channelNumber',
                                  style: const TextStyle(
                                    color: Color(0xFF00E5FF),
                                    fontWeight: FontWeight.w900,
                                    fontSize: 10,
                                    letterSpacing: 0.5,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Container(
                                  width: 24,
                                  height: 24,
                                  color: const Color(0xFF131A29),
                                  child: logoUrl.isNotEmpty
                                      ? Image.network(
                                          logoUrl,
                                          fit: BoxFit.contain,
                                          errorBuilder: (_, __, ___) =>
                                              const Icon(
                                            Icons.tv,
                                            color: Colors.white54,
                                            size: 14,
                                          ),
                                        )
                                      : const Icon(Icons.tv,
                                          color: Colors.white54, size: 14),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        channelName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 4, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: Colors.white12,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        resolution,
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 8.5,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              AnimatedBuilder(
                                animation: _pulseController,
                                builder: (context, child) {
                                  final Color badgeColor = widget
                                          .isPlayingDvrRecording
                                      ? const Color(0xFF9D4EDD)
                                      : (widget.isBehindLive ||
                                              _isManuallyBehindLive)
                                          ? const Color(0xFFFFB703)
                                          : (isSyncing
                                              ? const Color(0xFFFFB703)
                                              : const Color(0xFFFF1744));

                                  final String badgeLabel = widget
                                          .isPlayingDvrRecording
                                      ? 'GRABACIÓN'
                                      : (widget.isBehindLive ||
                                              _isManuallyBehindLive)
                                          ? 'DIFERIDO'
                                          : (isSyncing
                                              ? 'SINCRONIZANDO...'
                                              : 'EN VIVO');

                                  final bool isClickable =
                                      widget.isBehindLive ||
                                          widget.isPlayingDvrRecording ||
                                          _isManuallyBehindLive;

                                  return Focus(
                                    canRequestFocus: isClickable,
                                    onKeyEvent: (node, event) {
                                      if (event is KeyDownEvent &&
                                          (event.logicalKey ==
                                                  LogicalKeyboardKey.select ||
                                              event.logicalKey ==
                                                  LogicalKeyboardKey.enter ||
                                              event.logicalKey ==
                                                  LogicalKeyboardKey
                                                      .gameButtonA)) {
                                        if (isClickable &&
                                            widget.onJumpToLive != null) {
                                          widget.onJumpToLive!();
                                          setState(() {
                                            _isManuallyBehindLive = false;
                                          });
                                        }
                                        return KeyEventResult.handled;
                                      }
                                      return KeyEventResult.ignored;
                                    },
                                    child: Builder(
                                      builder: (context) {
                                        final hasFocus =
                                            Focus.of(context).hasFocus;
                                        return GestureDetector(
                                          onTap: isClickable
                                              ? () {
                                                  if (widget.onJumpToLive !=
                                                      null) {
                                                    widget.onJumpToLive!();
                                                    setState(() {
                                                      _isManuallyBehindLive =
                                                          false;
                                                    });
                                                  }
                                                }
                                              : null,
                                          child: AnimatedContainer(
                                            duration: const Duration(
                                                milliseconds: 150),
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 6, vertical: 3),
                                            decoration: BoxDecoration(
                                              color: hasFocus
                                                  ? badgeColor
                                                  : badgeColor.withOpacity(
                                                      0.2 +
                                                          (_pulseController
                                                                  .value *
                                                              0.25)),
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                              border: Border.all(
                                                color: hasFocus
                                                    ? Colors.white
                                                    : badgeColor.withOpacity(
                                                        0.6 +
                                                            (_pulseController
                                                                    .value *
                                                                0.4)),
                                                width: hasFocus ? 1.5 : 0.8,
                                              ),
                                              boxShadow: hasFocus
                                                  ? [
                                                      BoxShadow(
                                                          color: badgeColor
                                                              .withOpacity(0.8),
                                                          blurRadius: 10)
                                                    ]
                                                  : [],
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(Icons.circle,
                                                    color: hasFocus
                                                        ? Colors.black
                                                        : badgeColor,
                                                    size: 6),
                                                const SizedBox(width: 3),
                                                Text(
                                                  badgeLabel,
                                                  style: TextStyle(
                                                    color: hasFocus
                                                        ? Colors.black
                                                        : Colors.white,
                                                    fontSize: 8.5,
                                                    fontWeight: FontWeight.w900,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  );
                                },
                              ),
                              const SizedBox(width: 8),
                              Focus(
                                canRequestFocus: false,
                                child: GestureDetector(
                                  onTap: widget.onPlayPause,
                                  child: Icon(
                                    widget.isPlaying
                                        ? Icons.pause_circle_filled
                                        : Icons.play_circle_filled,
                                    color: const Color(0xFF00E5FF),
                                    size: 26,
                                  ),
                                ),
                              ),
                              if (widget.onToggleFullScreen != null) ...[
                                const SizedBox(width: 6),
                                Focus(
                                  onKeyEvent: (node, event) {
                                    if (event is KeyDownEvent &&
                                        (event.logicalKey ==
                                                LogicalKeyboardKey.select ||
                                            event.logicalKey ==
                                                LogicalKeyboardKey.enter ||
                                            event.logicalKey ==
                                                LogicalKeyboardKey
                                                    .gameButtonA)) {
                                      widget.onToggleFullScreen!();
                                      return KeyEventResult.handled;
                                    }
                                    return KeyEventResult.ignored;
                                  },
                                  child: Builder(
                                    builder: (context) {
                                      final hasFocus =
                                          Focus.of(context).hasFocus;
                                      return InkWell(
                                        onTap: widget.onToggleFullScreen,
                                        borderRadius: BorderRadius.circular(6),
                                        child: AnimatedContainer(
                                          duration:
                                              const Duration(milliseconds: 150),
                                          padding: const EdgeInsets.all(5),
                                          decoration: BoxDecoration(
                                            color: hasFocus
                                                ? const Color(0xFFC77DFF)
                                                : const Color(0xFF7B2CBF)
                                                    .withOpacity(0.35),
                                            borderRadius:
                                                BorderRadius.circular(6),
                                            border: Border.all(
                                                color: hasFocus
                                                    ? Colors.white
                                                    : const Color(0xFFC77DFF),
                                                width: hasFocus ? 1.5 : 0.8),
                                            boxShadow: hasFocus
                                                ? [
                                                    BoxShadow(
                                                        color: const Color(
                                                                0xFFC77DFF)
                                                            .withOpacity(0.8),
                                                        blurRadius: 10)
                                                  ]
                                                : [],
                                          ),
                                          child: Icon(
                                            widget.isFullScreen
                                                ? Icons.fullscreen_exit
                                                : Icons.fullscreen,
                                            color: hasFocus
                                                ? Colors.black
                                                : Colors.white,
                                            size: 16,
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 6),

                          // Fila 2: Programa y Horario
                          Row(
                            children: [
                              Icon(
                                widget.isPlayingDvrRecording
                                    ? Icons.fiber_smart_record
                                    : Icons.play_arrow,
                                color: const Color(0xFF00E5FF),
                                size: 12,
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  widget.isPlayingDvrRecording
                                      ? (widget.dvrRecordingTitle ??
                                          currentProg.title)
                                      : currentProg.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                widget.isPlayingDvrRecording
                                    ? 'DESDE INICIO'
                                    : currentProg.timeFormatted,
                                style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),

                          // Barra de Progreso interactiva para Películas/Series y delgada para En Vivo
                          if (_isVodContent && widget.onSeek != null)
                            StreamBuilder<Duration>(
                              stream: widget.durationStream,
                              initialData: widget.initialDuration,
                              builder: (context, durSnap) {
                                final total = durSnap.data ?? Duration.zero;
                                final maxSecs = total.inSeconds > 0
                                    ? total.inSeconds.toDouble()
                                    : 1.0;
                                return StreamBuilder<Duration>(
                                  stream: widget.positionStream,
                                  initialData: widget.initialPosition,
                                  builder: (context, posSnap) {
                                    final pos = posSnap.data ?? Duration.zero;
                                    final curSecs = pos.inSeconds
                                        .toDouble()
                                        .clamp(0.0, maxSecs);
                                    return Row(
                                      children: [
                                        Text(
                                          _formatDuration(pos),
                                          style: const TextStyle(
                                            color: Color(0xFF00E5FF),
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        Expanded(
                                          child: SliderTheme(
                                            data: SliderTheme.of(context).copyWith(
                                              trackHeight: 3.5,
                                              thumbShape: const RoundSliderThumbShape(
                                                  enabledThumbRadius: 6),
                                              overlayShape: const RoundSliderOverlayShape(
                                                  overlayRadius: 12),
                                              activeTrackColor: const Color(0xFF00E5FF),
                                              inactiveTrackColor: Colors.white24,
                                              thumbColor: const Color(0xFF00E5FF),
                                            ),
                                            child: Slider(
                                              min: 0.0,
                                              max: maxSecs,
                                              value: curSecs,
                                              onChanged: (val) {
                                                widget.onUserInteraction?.call();
                                                widget.onSeek!(
                                                    Duration(seconds: val.toInt()));
                                              },
                                            ),
                                          ),
                                        ),
                                        Text(
                                          _formatDuration(total),
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    );
                                  },
                                );
                              },
                            )
                          else
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: currentProg.progress.clamp(0.0, 1.0),
                                backgroundColor: Colors.white12,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  isSyncing
                                      ? const Color(0xFFFFB703)
                                      : const Color(0xFF00E5FF),
                                ),
                                minHeight: 2.5,
                              ),
                            ),
                          const SizedBox(height: 8),

                          // Fila 3: Controles Timeshift, Favoritos, Canales y Opciones
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                _buildCompactControlChip(
                                  focusNode: _playPauseFocusNode,
                                  icon: widget.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  label: widget.isPlaying ? 'PAUSA' : 'PLAY',
                                  borderColor: const Color(0xFF00E5FF),
                                  bgColor:
                                      const Color(0xFF00E5FF).withOpacity(0.25),
                                  iconColor: const Color(0xFF00E5FF),
                                  onTap: widget.onPlayPause,
                                ),
                                const SizedBox(width: 6),
                                if (widget.onToggleFavorite != null) ...[
                                  _buildCompactControlChip(
                                    icon: widget.isFavorite
                                        ? Icons.star_rounded
                                        : Icons.star_border_rounded,
                                    label:
                                        widget.isFavorite ? 'FAV ★' : 'FAVORITO',
                                    borderColor: const Color(0xFFFFD600),
                                    bgColor: widget.isFavorite
                                        ? const Color(0xFFFFD600)
                                            .withOpacity(0.32)
                                        : const Color(0xFFFFD600)
                                            .withOpacity(0.12),
                                    iconColor: const Color(0xFFFFD600),
                                    onTap: widget.onToggleFavorite!,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.onOpenChannelList != null) ...[
                                  _buildCompactControlChip(
                                    icon: Icons.view_list_rounded,
                                    label: 'CANALES',
                                    borderColor: const Color(0xFFC77DFF),
                                    bgColor: const Color(0xFF7B2CBF)
                                        .withOpacity(0.35),
                                    iconColor: const Color(0xFFC77DFF),
                                    onTap: widget.onOpenChannelList!,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.onToggleChat != null) ...[
                                  _buildCompactControlChip(
                                    icon: widget.isChatOpen
                                        ? Icons.forum_rounded
                                        : Icons.chat_bubble_outline_rounded,
                                    label:
                                        widget.isChatOpen ? 'CHAT ON' : 'CHAT',
                                    borderColor: const Color(0xFFFFD600),
                                    bgColor: widget.isChatOpen
                                        ? const Color(0xFFFFD600)
                                            .withOpacity(0.32)
                                        : const Color(0xFFFFD600)
                                            .withOpacity(0.14),
                                    iconColor: const Color(0xFFFFD600),
                                    onTap: widget.onToggleChat!,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.onSearch != null) ...[
                                  _buildCompactControlChip(
                                    icon: Icons.search,
                                    label: 'BÚSQUEDA IA',
                                    borderColor: const Color(0xFF00E5FF)
                                        .withOpacity(0.6),
                                    bgColor: const Color(0xFF00E5FF)
                                        .withOpacity(0.2),
                                    iconColor: const Color(0xFF00E5FF),
                                    onTap: widget.onSearch!,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.onRewind15s != null) ...[
                                  _buildCompactControlChip(
                                    icon: Icons.replay_10,
                                    label: '-15s',
                                    borderColor: Colors.white24,
                                    bgColor: Colors.white10,
                                    onTap: () {
                                      widget.onRewind15s!();
                                      setState(() {
                                        _isManuallyBehindLive = true;
                                      });
                                    },
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.onForward15s != null) ...[
                                  _buildCompactControlChip(
                                    icon: Icons.forward_10,
                                    label: '+15s',
                                    borderColor: Colors.white24,
                                    bgColor: Colors.white10,
                                    onTap: () {
                                      widget.onForward15s!();
                                    },
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if ((widget.isBehindLive ||
                                        widget.isPlayingDvrRecording ||
                                        _isManuallyBehindLive) &&
                                    widget.onJumpToLive != null) ...[
                                  _buildCompactControlChip(
                                    icon: Icons.bolt,
                                    label: 'IR A VIVO',
                                    borderColor: const Color(0xFF00E5FF),
                                    bgColor: const Color(0xFF00E5FF)
                                        .withOpacity(0.22),
                                    iconColor: const Color(0xFF00E5FF),
                                    onTap: () {
                                      widget.onJumpToLive!();
                                      setState(() {
                                        _isManuallyBehindLive = false;
                                      });
                                    },
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (widget.onToggleRecord != null &&
                                    !widget.isPlayingDvrRecording) ...[
                                  ValueListenableBuilder<bool>(
                                    valueListenable:
                                        DvrRecordingService.isRecordingNotifier,
                                    builder: (context, isRec, _) {
                                      return _buildCompactControlChip(
                                        icon: isRec
                                            ? Icons.stop_circle
                                            : Icons.fiber_manual_record,
                                        label: isRec ? 'STOP' : 'REC',
                                        borderColor: const Color(0xFFFF1744),
                                        bgColor: isRec
                                            ? const Color(0xFFFF1744)
                                                .withOpacity(0.40)
                                            : const Color(0xFFFF1744)
                                                .withOpacity(0.16),
                                        iconColor: const Color(0xFFFF1744),
                                        onTap: widget.onToggleRecord!,
                                      );
                                    },
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                if (!_isVodContent && widget.onOpenEpg != null) ...[
                                  _buildCompactControlChip(
                                    icon: Icons.calendar_month,
                                    label: 'EPG',
                                    borderColor: const Color(0xFFC77DFF)
                                        .withOpacity(0.6),
                                    bgColor: const Color(0xFF7B2CBF)
                                        .withOpacity(0.35),
                                    iconColor: const Color(0xFFFFB703),
                                    onTap: widget.onOpenEpg!,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                ValueListenableBuilder<String>(
                                  valueListenable: PlayerSettingsService
                                      .subtitleTrackNotifier,
                                  builder: (context, activeSubLang, _) {
                                    final bool isCcActive =
                                        activeSubLang != 'Desactivado' &&
                                            activeSubLang.isNotEmpty;
                                    return _buildCompactControlChip(
                                      icon: Icons.closed_caption,
                                      label: _getCcShortBadge(activeSubLang),
                                      borderColor: isCcActive
                                          ? const Color(0xFF00E5FF)
                                          : Colors.white24,
                                      bgColor: isCcActive
                                          ? const Color(0xFF00E5FF)
                                              .withOpacity(0.24)
                                          : Colors.white10,
                                      iconColor: isCcActive
                                          ? const Color(0xFF00E5FF)
                                          : Colors.white70,
                                      onTap: () {
                                        PlayerSettingsService
                                            .showLiveCcLanguageModal(context);
                                      },
                                    );
                                  },
                                ),
                                const SizedBox(width: 6),
                                _buildCompactControlChip(
                                  icon: Icons.settings_input_component,
                                  label: 'ADV',
                                  borderColor:
                                      const Color(0xFF00E5FF).withOpacity(0.6),
                                  bgColor:
                                      const Color(0xFF00E5FF).withOpacity(0.2),
                                  iconColor: const Color(0xFF00E5FF),
                                  onTap: () {
                                    showModalBottomSheet(
                                      context: context,
                                      backgroundColor: Colors.transparent,
                                      isScrollControlled: true,
                                      builder: (context) =>
                                          const AdvancedPlayerSettingsSheet(),
                                    );
                                  },
                                ),
                                if (!_isVodContent) ...[
                                  const SizedBox(width: 6),
                                  _buildCompactControlChip(
                                    icon: Icons.skip_previous,
                                    label: 'CH-',
                                  borderColor: Colors.white12,
                                  bgColor: Colors.white10,
                                  onTap: () {
                                    widget.onPrevious();
                                    setState(() {
                                      _isManuallyBehindLive = false;
                                    });
                                  },
                                ),
                                const SizedBox(width: 6),
                                _buildCompactControlChip(
                                  icon: Icons.skip_next,
                                  label: 'CH+',
                                  borderColor: Colors.white12,
                                  bgColor: Colors.white10,
                                  onTap: () {
                                    widget.onNext();
                                    setState(() {
                                      _isManuallyBehindLive = false;
                                    });
                                  },
                                ),
                                const SizedBox(width: 10),
                                Text(
                                    'Sig: ${nextProg.title}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white54, fontSize: 9.5),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCompactControlChip({
    FocusNode? focusNode,
    required IconData icon,
    required String label,
    required Color borderColor,
    required Color bgColor,
    required VoidCallback onTap,
    Color iconColor = Colors.white70,
  }) {
    return Builder(
      builder: (chipCtx) => Focus(
        focusNode: focusNode,
        onFocusChange: (hasFocus) {
          if (hasFocus) {
            widget.onUserInteraction?.call();
            if (chipCtx.mounted) {
              Scrollable.ensureVisible(
                chipCtx,
                alignment: 0.5,
                duration: const Duration(milliseconds: 160),
              );
            }
          }
        },
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.select ||
                  event.logicalKey == LogicalKeyboardKey.enter ||
                  event.logicalKey == LogicalKeyboardKey.gameButtonA)) {
            widget.onUserInteraction?.call();
            onTap();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Builder(
          builder: (context) {
            final hasFocus = Focus.of(context).hasFocus;
            final effectiveBgColor = hasFocus ? Colors.white : bgColor;
            final effectiveBorderColor =
                hasFocus ? const Color(0xFF00E5FF) : borderColor;
            final effectiveIconColor = hasFocus ? Colors.black : iconColor;
            final effectiveTextColor = hasFocus ? Colors.black : Colors.white;

            return GestureDetector(
              onTap: () {
                widget.onUserInteraction?.call();
                onTap();
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: effectiveBgColor,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: effectiveBorderColor,
                    width: hasFocus ? 2.0 : 0.9,
                  ),
                  boxShadow: hasFocus
                      ? [
                          BoxShadow(
                            color: const Color(0xFF00E5FF).withOpacity(0.75),
                            blurRadius: 10,
                          )
                        ]
                      : [],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, color: effectiveIconColor, size: 14),
                    const SizedBox(width: 4),
                    Text(
                      label,
                      style: TextStyle(
                        color: effectiveTextColor,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}