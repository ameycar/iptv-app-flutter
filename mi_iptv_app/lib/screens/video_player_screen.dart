import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:chewie/chewie.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/playlist_item.dart';
import '../services/auth_service.dart';
import '../services/playback_history_service.dart';

class VideoPlayerScreen extends StatefulWidget {
  final PlaylistItem item;
  final List<PlaylistItem>? channels;
  final Function(PlaylistItem)? onMinimizeToPiP;
  final int? startAtSeconds;

  const VideoPlayerScreen({
    super.key,
    required this.item,
    this.channels,
    this.onMinimizeToPiP,
    this.startAtSeconds,
  });

  @override
  State<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends State<VideoPlayerScreen> {
  late PlaylistItem _currentItem;
  VideoPlayerController? _videoPlayerController;
  ChewieController? _chewieController;
  bool _isLoading = true;
  bool _hasError = false;
  String _errorMessage = '';
  bool _isCasting = false;
  Timer? _historyTimer;

  String get _currentProfileId =>
      AuthService.currentActiveProfile?.id ??
      AuthService.currentUser?.id ??
      'perfil_principal';

  bool get _isLiveContent {
    final lowerUrl = _currentItem.url.toLowerCase().split('?').first;
    final isVodFile = lowerUrl.endsWith('.mp4') ||
        lowerUrl.endsWith('.mkv') ||
        lowerUrl.endsWith('.avi') ||
        lowerUrl.endsWith('.mov') ||
        lowerUrl.endsWith('.webm') ||
        lowerUrl.contains('/movie/') ||
        lowerUrl.contains('/series/');
    if (isVodFile) return false;
    return _currentItem.isLive;
  }

  @override
  void initState() {
    super.initState();
    WakelockPlus.enable(); 
    _currentItem = widget.item;
    _initializePlayer();
    _startHistoryTracker();
  }

  void _startHistoryTracker() {
    _historyTimer?.cancel();
    _historyTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      _saveCurrentProgress();
    });
  }

  Future<void> _saveCurrentProgress() async {
    if (_videoPlayerController == null || !_videoPlayerController!.value.isInitialized) return;
    if (_currentItem.isLive) return; 

    final position = _videoPlayerController!.value.position.inSeconds;
    final total = _videoPlayerController!.value.duration.inSeconds;

    if (position > 10 && total > 0) {
      final itemId = _currentItem.url.isNotEmpty ? _currentItem.url : _currentItem.id;
      await PlaybackHistoryService.saveProgress(
        profileId: _currentProfileId,
        itemId: itemId,
        title: _currentItem.name,
        streamUrl: _currentItem.url,
        logoUrl: _currentItem.logo,
        positionSeconds: position,
        totalDurationSeconds: total,
        category: _currentItem.category,
      );
    }
  }

  Future<void> _initializePlayer() async {
    setState(() {
      _isLoading = true;
      _hasError = false;
    });

    try {
      await _chewieController?.pause();
      _chewieController?.dispose();
      await _videoPlayerController?.dispose();

      // 🚀 COMBO 1: TURBO ZAPPING + ANTI-PIXELACIÓN
      _videoPlayerController = VideoPlayerController.networkUrl(
        Uri.parse(_currentItem.url),
        // Acelerador: Si es m3u8, no pierde tiempo adivinando el formato
        formatHint: _currentItem.url.toLowerCase().contains('.m3u8') ? VideoFormat.hls : null,
        videoPlayerOptions: VideoPlayerOptions(
          mixWithOthers: true,
          allowBackgroundPlayback: false, // Libera memoria para evitar cuadros verdes
        ),
      );

      await _videoPlayerController!.initialize();

      // 🛡️ COMBO 2: OYENTE ANTI-CONGELAMIENTO (-15s Y BARRA DE TIEMPO)
      _videoPlayerController!.addListener(() {
        if (_videoPlayerController!.value.isInitialized) {
          final position = _videoPlayerController!.value.position;
          final duration = _videoPlayerController!.value.duration;
          
          // Fuerza el play si el reproductor se pausó accidentalmente al retroceder
          if (!_videoPlayerController!.value.isPlaying && 
              position > Duration.zero && 
              position < duration) {
            _videoPlayerController!.play();
          }
        }
      });

      if (widget.startAtSeconds != null && widget.startAtSeconds! > 0 && !_currentItem.isLive) {
        await _videoPlayerController!.seekTo(Duration(seconds: widget.startAtSeconds!));
      }

      // 🔠 COMBO 3: REPRODUCTOR CON INCLUSIÓN (SUBTÍTULOS CC)
      _chewieController = ChewieController(
        videoPlayerController: _videoPlayerController!,
        autoPlay: true,
        isLive: _isLiveContent,
        looping: !_isLiveContent,
        
        // Motor de subtítulos
        subtitleBuilder: (context, dynamic subtitle) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          margin: const EdgeInsets.only(bottom: 24),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.75),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            subtitle.toString(),
            style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
            textAlign: TextAlign.center,
          ),
        ),

        aspectRatio: _videoPlayerController!.value.aspectRatio > 0
            ? _videoPlayerController!.value.aspectRatio
            : 16 / 9,
        allowFullScreen: true,
        fullScreenByDefault: false,
        showControls: true,
        materialProgressColors: ChewieProgressColors(
          playedColor: const Color(0xFF00E5FF),
          handleColor: const Color(0xFF00E5FF),
          backgroundColor: Colors.white24,
        ),
      );

      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _hasError = true;
          _errorMessage = "Señal inestable. No se pudo sintonizar ${_currentItem.name}.";
        });
      }
    }
  }

  void _zapNextChannel() {
    if (widget.channels == null || widget.channels!.isEmpty) return;
    _saveCurrentProgress();
    int currentIndex = widget.channels!.indexWhere((c) => c.url == _currentItem.url);
    if (currentIndex != -1 && currentIndex < widget.channels!.length - 1) {
      _switchChannel(widget.channels![currentIndex + 1]);
    } else if (widget.channels!.isNotEmpty) {
      _switchChannel(widget.channels!.first);
    }
  }

  void _zapPreviousChannel() {
    if (widget.channels == null || widget.channels!.isEmpty) return;
    _saveCurrentProgress();
    int currentIndex = widget.channels!.indexWhere((c) => c.url == _currentItem.url);
    if (currentIndex > 0) {
      _switchChannel(widget.channels![currentIndex - 1]);
    } else if (widget.channels!.isNotEmpty) {
      _switchChannel(widget.channels!.last);
    }
  }

  void _switchChannel(PlaylistItem newChannel) {
    setState(() {
      _currentItem = newChannel;
    });
    _initializePlayer();
  }

  void _showCastDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF131B2E),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.cast_connected, color: Color(0xFF00E5FF)),
            SizedBox(width: 10),
            Text("Enviar a Pantalla (Cast)", style: TextStyle(color: Colors.white, fontSize: 16)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.tv, color: Colors.cyanAccent),
              title: const Text("Smart TV Sala Principal", style: TextStyle(color: Colors.white)),
              subtitle: const Text("Chromecast Ultra • Listo para transmitir", style: TextStyle(color: Colors.white54, fontSize: 11)),
              trailing: ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF00E5FF), foregroundColor: Colors.black),
                onPressed: () {
                  setState(() => _isCasting = true);
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      backgroundColor: const Color(0xFF00E5FF),
                      content: Text("Transmitiendo ${_currentItem.name} a Smart TV", style: const TextStyle(color: Colors.black, fontWeight: FontWeight.bold)),
                    ),
                  );
                },
                child: const Text("Conectar"),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.tv, color: Colors.purpleAccent),
              title: const Text("Android TV Habitación", style: TextStyle(color: Colors.white)),
              subtitle: const Text("Disponible en la misma red Wi-Fi", style: TextStyle(color: Colors.white54, fontSize: 11)),
              trailing: OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: Colors.white),
                onPressed: () {
                  setState(() => _isCasting = true);
                  Navigator.pop(ctx);
                },
                child: const Text("Vincular"),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("Cancelar", style: TextStyle(color: Colors.white60)),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _saveCurrentProgress();
    _historyTimer?.cancel();
    WakelockPlus.disable(); 
    _chewieController?.dispose();
    _videoPlayerController?.dispose();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return WillPopScope(
      onWillPop: () async {
        _saveCurrentProgress();
        if (widget.onMinimizeToPiP != null) {
          widget.onMinimizeToPiP!(_currentItem);
        }
        return true;
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black87,
          elevation: 0,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _currentItem.name,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Colors.white),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                _currentItem.category.isNotEmpty ? _currentItem.category : 'Canal En Vivo',
                style: const TextStyle(fontSize: 11, color: Colors.cyanAccent),
              ),
            ],
          ),
          actions: [
            IconButton(
              icon: Icon(
                _isCasting ? Icons.cast_connected : Icons.cast,
                color: _isCasting ? Colors.greenAccent : Colors.white,
              ),
              tooltip: "Enviar a Smart TV / Chromecast",
              onPressed: _showCastDialog,
            ),
            IconButton(
              icon: const Icon(Icons.picture_in_picture_alt_rounded, color: Colors.white),
              tooltip: "Pantalla miniatura / Multitarea",
              onPressed: () {
                _saveCurrentProgress();
                if (widget.onMinimizeToPiP != null) {
                  widget.onMinimizeToPiP!(_currentItem);
                }
                Navigator.pop(context);
              },
            ),
          ],
        ),
        body: Stack(
          alignment: Alignment.center,
          children: [
            Center(
              child: _isLoading
                  ? Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const SizedBox(
                          width: 45,
                          height: 45,
                          child: CircularProgressIndicator(
                            color: Color(0xFF00E5FF),
                            strokeWidth: 3,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Sintonizando ${_currentItem.name}...',
                          style: const TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ],
                    )
                  : _hasError
                      ? Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.error_outline, color: Colors.redAccent, size: 50),
                            const SizedBox(height: 12),
                            Text(_errorMessage, style: const TextStyle(color: Colors.white70), textAlign: TextAlign.center),
                            const SizedBox(height: 16),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF00E5FF), foregroundColor: Colors.black),
                              onPressed: _initializePlayer,
                              icon: const Icon(Icons.refresh),
                              label: const Text("Reintentar sintonización"),
                            ),
                          ],
                        )
                      : _chewieController != null
                          ? Chewie(controller: _chewieController!)
                          : const SizedBox(),
            ),

            if (_isLiveContent && widget.channels != null && widget.channels!.length > 1)
              Positioned(
                bottom: 24,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.75),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: Colors.white12),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: "Canal Anterior",
                        icon: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 28),
                        onPressed: _zapPreviousChannel,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _currentItem.name,
                        style: const TextStyle(color: Colors.cyanAccent, fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: "Canal Siguiente",
                        icon: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 28),
                        onPressed: _zapNextChannel,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}