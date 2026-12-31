import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/pages/server_page.dart';
import 'package:flutter_hbb/mobile/pages/settings_page.dart';
import 'package:flutter_hbb/web/settings_page.dart';
import 'package:get/get.dart';
import '../../common.dart';
import '../../consts.dart';
import '../../common/widgets/chat_page.dart';
import '../../models/platform_model.dart';
import '../../models/state_model.dart';
import 'connection_page.dart';

abstract class PageShape extends Widget {
  final String title = "";
  final Widget icon = Icon(null);
  final List<Widget> appBarActions = [];
}

class HomePage extends StatefulWidget {
  static final homeKey = GlobalKey<HomePageState>();

  HomePage() : super(key: homeKey);

  @override
  HomePageState createState() => HomePageState();
}

class HomePageState extends State<HomePage> {
  var _selectedIndex = 0;
  int get selectedIndex => _selectedIndex;
  final List<PageShape> _pages = [];
  int _chatPageTabIndex = -1;
  bool get isChatPageCurrentTab => isAndroid
      ? _selectedIndex == _chatPageTabIndex
      : false; // change this when ios have chat page

  void refreshPages() {
    setState(() {
      initPages();
    });
  }

  @override
  void initState() {
    super.initState();
    initPages();
    if (isIOS) {
      _ensureDefaultIosHbbs();
    }
  }

  static const _defaultIosHbbsHost = '82.109.96.193';
  static const _defaultIosHbbsKey =
      'BGun0V9ZwxzGqqLVnWfUd0t7MTX8WUrYPAsz4cQ0PFA=';

  void _ensureDefaultIosHbbs() {
    try {
      final currentServer =
          bind.mainGetOptionSync(key: 'custom-rendezvous-server').trim();
      final currentKey = bind.mainGetOptionSync(key: 'key').trim();
      if (currentServer.isEmpty && currentKey.isEmpty) {
        bind.mainSetOption(
            key: 'custom-rendezvous-server', value: _defaultIosHbbsHost);
        bind.mainSetOption(key: 'key', value: _defaultIosHbbsKey);
        bind.mainSetOption(key: 'relay-server', value: '');
      }
      final effectiveServer =
          (currentServer.isEmpty && currentKey.isEmpty)
              ? _defaultIosHbbsHost
              : currentServer;
      // One-time migration for the built-in OSS hbbs on sgp: it does not run
      // the TCP KeyExchange required by WebRTC signalling (causing an 18s
      // READ_TIMEOUT stall before falling back to IPv6 UDP), and the pure TCP
      // punch branch omits IPv6 candidates. Keep IPv6/UDP punching enabled and
      // disable WebRTC + TCP punch so the first attempt dials IPv6 directly.
      const migratedKey = 'ios-p2p-defaults-v2';
      if (effectiveServer == _defaultIosHbbsHost &&
          bind.mainGetLocalOption(key: migratedKey) != 'Y') {
        bind.mainSetLocalOption(key: kOptionEnableUdpPunch, value: 'Y');
        bind.mainSetLocalOption(key: kOptionEnableIpv6Punch, value: 'Y');
        bind.mainSetLocalOption(key: kOptionEnableWebrtc, value: 'N');
        bind.mainSetLocalOption(key: kOptionEnableTcpPunch, value: 'N');
        bind.mainSetLocalOption(key: migratedKey, value: 'Y');
      }
    } catch (_) {}
  }

  void initPages() {
    _pages.clear();
    if (!bind.isIncomingOnly()) {
      _pages.add(ConnectionPage(
        appBarActions: [],
      ));
    }
    if (isAndroid && !bind.isOutgoingOnly()) {
      _chatPageTabIndex = _pages.length;
      _pages.addAll([ChatPage(type: ChatPageType.mobileMain), ServerPage()]);
    }
    _pages.add(SettingsPage());
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final iosPageBg = isDark ? const Color(0xFF0A0B0F) : const Color(0xFFF4F6FA);
    final iosNavBg = isDark ? const Color(0xFF0E1016) : Colors.white;
    final iosNavBorder = isDark ? const Color(0x14FFFFFF) : const Color(0x140F172A);
    return WillPopScope(
        onWillPop: () async {
          if (_selectedIndex != 0) {
            setState(() {
              _selectedIndex = 0;
            });
          } else {
            return true;
          }
          return false;
        },
        child: Scaffold(
          backgroundColor: isIOS ? iosPageBg : null,
          appBar: isIOS && _selectedIndex == 0
              ? null
              : AppBar(
                  backgroundColor: isIOS ? iosPageBg : null,
                  elevation: isIOS ? 0 : null,
                  centerTitle: true,
                  title: appTitle(),
                  actions: _pages.elementAt(_selectedIndex).appBarActions,
                ),
          bottomNavigationBar: Container(
            decoration: isIOS
                ? BoxDecoration(
                    color: iosNavBg,
                    border: Border(
                      top: BorderSide(color: iosNavBorder, width: 0.6),
                    ),
                  )
                : null,
            child: BottomNavigationBar(
              key: navigationBarKey,
              backgroundColor: isIOS ? iosNavBg : null,
              elevation: isIOS ? 0 : 8,
              items: _pages
                  .map((page) =>
                      BottomNavigationBarItem(icon: page.icon, label: page.title))
                  .toList(),
              currentIndex: _selectedIndex,
              type: BottomNavigationBarType.fixed,
              selectedItemColor: isIOS
                  ? (isDark ? const Color(0xFF3B82F6) : const Color(0xFF2563EB))
                  : MyTheme.accent,
              unselectedItemColor: isIOS
                  ? (isDark ? Colors.white38 : const Color(0xFF64748B))
                  : MyTheme.darkGray,
              onTap: (index) => setState(() {
                // close chat overlay when go chat page
                if (_selectedIndex != index) {
                  _selectedIndex = index;
                  if (isChatPageCurrentTab) {
                    gFFI.chatModel.hideChatIconOverlay();
                    gFFI.chatModel.hideChatWindowOverlay();
                    gFFI.chatModel.mobileClearClientUnread(
                        gFFI.chatModel.currentKey.connId);
                  }
                }
              }),
            ),
          ),
          body: _pages.elementAt(_selectedIndex),
        ));
  }

  Widget appTitle() {
    final currentUser = gFFI.chatModel.currentUser;
    final currentKey = gFFI.chatModel.currentKey;
    if (isChatPageCurrentTab &&
        currentUser != null &&
        currentKey.peerId.isNotEmpty) {
      final connected =
          gFFI.serverModel.clients.any((e) => e.id == currentKey.connId);
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Tooltip(
            message: currentKey.isOut
                ? translate('Outgoing connection')
                : translate('Incoming connection'),
            child: Icon(
              currentKey.isOut
                  ? Icons.call_made_rounded
                  : Icons.call_received_rounded,
            ),
          ),
          Expanded(
            child: Center(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    "${currentUser.firstName}   ${currentUser.id}",
                  ),
                  if (connected)
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color.fromARGB(255, 133, 246, 199)),
                    ).marginSymmetric(horizontal: 2),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return Text(bind.mainGetAppNameSync());
  }
}

class WebHomePage extends StatelessWidget {
  final connectionPage =
      ConnectionPage(appBarActions: <Widget>[const WebSettingsPage()]);

  @override
  Widget build(BuildContext context) {
    stateGlobal.isInMainPage = true;
    handleUnilink(context);
    return Scaffold(
      // backgroundColor: MyTheme.grayBg,
      appBar: AppBar(
        centerTitle: true,
        title: Text("${bind.mainGetAppNameSync()} (Preview)"),
        actions: connectionPage.appBarActions,
      ),
      body: connectionPage,
    );
  }

  handleUnilink(BuildContext context) {
    if (webInitialLink.isEmpty) {
      return;
    }
    final link = webInitialLink;
    webInitialLink = '';
    final splitter = ["/#/", "/#", "#/", "#"];
    var fakelink = '';
    for (var s in splitter) {
      if (link.contains(s)) {
        var list = link.split(s);
        if (list.length < 2 || list[1].isEmpty) {
          return;
        }
        list.removeAt(0);
        fakelink = "rustdesk://${list.join(s)}";
        break;
      }
    }
    if (fakelink.isEmpty) {
      return;
    }
    final uri = Uri.tryParse(fakelink);
    if (uri == null) {
      return;
    }
    final args = urlLinkToCmdArgs(uri);
    if (args == null || args.isEmpty) {
      return;
    }
    bool isFileTransfer = false;
    bool isViewCamera = false;
    bool isTerminal = false;
    String? id;
    String? password;
    for (int i = 0; i < args.length; i++) {
      switch (args[i]) {
        case '--connect':
        case '--play':
          id = args[i + 1];
          i++;
          break;
        case '--file-transfer':
          isFileTransfer = true;
          id = args[i + 1];
          i++;
          break;
        case '--view-camera':
          isViewCamera = true;
          id = args[i + 1];
          i++;
          break;
        case '--terminal':
          isTerminal = true;
          id = args[i + 1];
          i++;
          break;
        case '--terminal-admin':
          setEnvTerminalAdmin();
          isTerminal = true;
          id = args[i + 1];
          i++;
          break;
        case '--password':
          password = args[i + 1];
          i++;
          break;
        default:
          break;
      }
    }
    if (id != null) {
      connect(context, id, 
        isFileTransfer: isFileTransfer, 
        isViewCamera: isViewCamera, 
        isTerminal: isTerminal,
        password: password);
    }
  }
}
