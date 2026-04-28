import 'dart:math';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: 'https://wthocrbadngmfcaapcjb.supabase.co',
    anonKey: 'sb_publishable_ioHtUu-2zSkPVGkF91RliA_AZfyfAtc',
    debug: true, // Enables full WebSocket tracing!
  );
  runApp(const BroadcastApp());
}

class BroadcastApp extends StatelessWidget {
  const BroadcastApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Global Broadcast Chat',
      home: ChatScreen(),
    );
  }
}

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final SupabaseClient _client = Supabase.instance.client;
  final List<Map<String, dynamic>> _messages = [];
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final String _anonymousUsername =
      'Anon-${Random().nextInt(10000).toString().padLeft(4, '0')}';

  RealtimeChannel? _channel;
  bool _isLoadingMessages = true;
  bool _isSendingMessage = false;

  @override
  void initState() {
    super.initState();
    _initializeChat();
  }

  Future<void> _initializeChat() async {
    await _loadMessages();

    // Also explicitly request broadcast on channel init if available
    _channel = _client.channel('room:global-chat');

    // Listen for custom trigger broadcasts
    _channel!.on(
      RealtimeListenTypes.broadcast,
      ChannelFilter(event: 'message_created'),
      (payload, [ref]) {
        print('Realtime broadcast received: $payload');
        final messageEnvelope = Map<String, dynamic>.from(payload as Map);
        _upsertMessage(messageEnvelope);
      },
    );

    // Fallback: Also listen to standard postgres changes in case the custom broadcast trigger isn't picking up
    _channel!.on(
      RealtimeListenTypes.postgresChanges,
      ChannelFilter(
        event: 'INSERT',
        schema: 'public',
        table: 'messages',
        filter: 'room=eq.global-chat',
      ),
      (payload, [ref]) {
        print('Realtime postgres changes received: $payload');
        final payloadMap = payload as Map;
        if (payloadMap.containsKey('new')) {
          final newMsg = Map<String, dynamic>.from(payloadMap['new'] as Map);
          _upsertMessage(newMsg);
        }
      },
    );

    // Also listen to everything generically to see what is coming in
    _channel!.on(RealtimeListenTypes.broadcast, ChannelFilter(event: '*'), (payload, [ref]) {
      print('Generic broadcast received: $payload');
    });
    
    _channel!.subscribe((status, [error]) {
      print('Channel subscription status: $status');
    });
  }

  Future<void> _loadMessages() async {
    try {
      final response = await _client
          .from('messages')
          .select()
          .eq('room', 'global-chat')
          .order('created_at', ascending: true)
          .limit(100);

      if (!mounted) {
        return;
      }

      setState(() {
        _messages
          ..clear()
          ..addAll(
            (response as List)
                .map((item) => Map<String, dynamic>.from(item as Map))
                .toList(),
          );
        _isLoadingMessages = false;
      });
      _scrollToBottom();
    } catch (error) {
      if (!mounted) {
        return;
      }

      setState(() {
        _isLoadingMessages = false;
      });
    }
  }

  Future<void> _sendMessage() async {
    final body = _messageController.text.trim();
    if (body.isEmpty || _isSendingMessage) {
      return;
    }

    setState(() {
      _isSendingMessage = true;
    });

    // Immediately clear text field to make it feel responsive
    _messageController.clear();

    // Add locally for optimistic UI
    final tempId = DateTime.now().toIso8601String();
    final localMsg = {
      'id': tempId,
      'room': 'global-chat',
      'username': _anonymousUsername,
      'body': body,
      'created_at': tempId,
    };
    _upsertMessage(localMsg);

    try {
      print('Sending message: $body');
      final response = await _client.from('messages').insert({
        'room': 'global-chat',
        'username': _anonymousUsername,
        'body': body,
      }).select('id, created_at').single();
      
      // Update local optimistic message with real details
      final idx = _messages.indexWhere((m) => m['id'] == tempId);
      if (idx != -1) {
         _messages[idx]['id'] = response['id'].toString();
         _messages[idx]['created_at'] = response['created_at'];
      }

      print('Sent successfully.');

      // Send a fallback client broadcast to ensure the other phone gets it instantly
      try {
        await _channel?.send(
          type: RealtimeListenTypes.broadcast,
          event: 'message_created',
          payload: {
            'id': response['id'].toString(),
            'room': 'global-chat',
            'username': _anonymousUsername,
            'body': body,
            'created_at': response['created_at'],
          },
        );
        print('Client broadcast dispatched.');
      } catch (e) {
        print('Client broadcast dispatch failed: $e');
      }
    } catch (error) {
      print('Failed to send message: $error');
      // If it fails, remove the optimistic message
      setState(() {
        _messages.removeWhere((m) => m['id'] == tempId);
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error sending message: $error')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSendingMessage = false;
        });
      }
    }
  }

  void _upsertMessage(Map<String, dynamic> rawPayload) {
    if (!mounted) {
      return;
    }

    // Supabase broadcast wraps messages in a payload dictionary.
    // If this object has a 'payload' map and NO 'id' at root, unwrap it.
    final Map<String, dynamic> message;
    if (rawPayload.containsKey('payload') &&
        rawPayload['payload'] is Map &&
        !rawPayload.containsKey('id')) {
      message = Map<String, dynamic>.from(rawPayload['payload'] as Map);
    } else {
      message = Map<String, dynamic>.from(rawPayload);
    }

    // Safety: ensure it's a valid message to render.
    if (message['id'] == null || message['created_at'] == null) {
      print('Ignored malformed message: $message');
      return;
    }

    setState(() {
      final messageId = message['id']?.toString();
      final existingIndex = _messages.indexWhere(
        (item) => item['id']?.toString() == messageId,
      );

      if (existingIndex >= 0) {
        _messages[existingIndex] = message;
      } else {
        _messages.add(message);
      }

      _messages.sort((left, right) {
        final leftTime = _parseTimestamp(left['created_at']);
        final rightTime = _parseTimestamp(right['created_at']);
        return leftTime.compareTo(rightTime);
      });
    });

    _scrollToBottom();
  }

  DateTime _parseTimestamp(dynamic value) {
    if (value is DateTime) {
      return value;
    }

    return DateTime.parse(value.toString());
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    _channel?.unsubscribe();
    _messageController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Global Broadcast Chat', 
            style: TextStyle(color: Color.fromARGB(202, 0, 0, 0))
            ),
        centerTitle: true,
        backgroundColor: Colors.blue.shade700,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(28),
          child: Padding(
            padding: const EdgeInsets.only(left: 16, right: 16, bottom: 10),
            child: Align(
              alignment: Alignment.center,
              child: Text(
                'Connected as $_anonymousUsername',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ),
          ),
        ),
      ),
      body: Column(
        children: [
          Expanded(
            child: _isLoadingMessages
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                ? const Center(
                    child: Text('No messages yet. Start the conversation.'),
                  )
                : ListView.builder(
                    controller: _scrollController,
                    padding: const EdgeInsets.all(12),
                    itemCount: _messages.length,
                    itemBuilder: (context, index) {
                      final message = _messages[index];
                      final isCurrentUser =
                          message['username'] == _anonymousUsername;
                      final timestamp = _parseTimestamp(message['created_at']);

                      return Align(
                        alignment: isCurrentUser
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: isCurrentUser
                                  ? Colors.blue.shade500
                                  : Colors.grey.shade200,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Column(
                              crossAxisAlignment: isCurrentUser
                                  ? CrossAxisAlignment.end
                                  : CrossAxisAlignment.start,
                              children: [
                                Text(
                                  message['username'].toString(),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isCurrentUser
                                        ? Colors.white
                                        : Colors.black54,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  message['body'].toString(),
                                  style: TextStyle(
                                    fontSize: 15,
                                    color: isCurrentUser
                                        ? Colors.white
                                        : Colors.black87,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  DateFormat('HH:mm').format(timestamp),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: isCurrentUser
                                        ? Colors.white70
                                        : Colors.black45,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border(top: BorderSide(color: Colors.grey.shade300)),
            ),
            child: SafeArea(
              top: false,
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _messageController,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _sendMessage(),
                      decoration: InputDecoration(
                        hintText: 'Type a message...',
                        filled: true,
                        fillColor: Colors.grey.shade100,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(20),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    height: 48,
                    width: 48,
                    child: ElevatedButton(
                      onPressed: _isSendingMessage ? null : _sendMessage,
                      style: ElevatedButton.styleFrom(
                        shape: const CircleBorder(),
                        padding: EdgeInsets.zero,
                        backgroundColor: Colors.blue.shade700,
                      ),
                      child: _isSendingMessage
                          ? const SizedBox(
                              height: 18,
                              width: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.send, color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
