import 'dart:async';
import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:dsh_remote/main.dart' show ChatView;
import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/dsh_theme.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'qa_data.dart';

class G extends RemoteGateway {
  @override
  bool get connected => true;
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (action == 'event.answer') {
      debugPrint('QA answer received');
      Future.delayed(const Duration(milliseconds: 450), next);
    }
    return <String, dynamic>{};
  }
}

final forms = asList(jsonDecode(data));
final c = AppController(gateway: G());
int i = -1;
void next() {
  i++;
  if (i >= forms.length) {
    c.notifyListeners();
    return;
  }
  final r = asMap(forms[i]);
  c.interactions['$i'] = PendingInteraction(
    eventId: '$i',
    event: i < 8 ? 'elicitation/request' : 'approval/request',
    request: r,
  );
  c.notifyListeners();
}

void main() {
  c.current = const SessionSummary(
    id: 'qa',
    title: '交互验证',
    cwd: 'work',
    running: false,
    pinned: false,
    archived: false,
  );
  next();
  runApp(
    MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
      theme: buildDshTheme(Brightness.dark),
      home: ListenableBuilder(
        listenable: c,
        builder: (context, _) => Scaffold(
          appBar: AppBar(
            title: Text('交互验证 · ${i + 1} / ${forms.length}'),
            actions: [
              IconButton(
                tooltip: '重新验证',
                icon: const Icon(Icons.refresh),
                onPressed: () {
                  c.interactions.clear();
                  i = -1;
                  next();
                },
              ),
            ],
          ),
          body: ChatView(c),
        ),
      ),
    ),
  );
}
