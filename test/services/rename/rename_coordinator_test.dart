import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/models/status_message.dart';
import 'package:halcyon_flutter/services/rename/rename_coordinator.dart';
import 'package:halcyon_flutter/services/rename/rename_progress.dart';
import 'package:halcyon_flutter/services/library/photo_status_store.dart';
import 'package:halcyon_flutter/models/rename_rule.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('RenameCoordinator', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp(
        'halcyon_rename_coordinator_',
      );
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    // -----------------------------------------------------------------
    // F1 / AC2: the status remap used to be driven by the PLANS (the
    // intent). Any plan that did not land left its star keyed to a name
    // that does not exist, and the next scan's stale-key cleanup deleted
    // it -- silent loss of the user's marks.
    // -----------------------------------------------------------------

    /// A coordinator over [tempDir] that re-reads its item list on every
    /// call, the way AppState's supplier callbacks do.
    ({RenameCoordinator coordinator, List<StatusMessage> messages})
    buildCoordinator({
      required PhotoStatusStore statusStore,
      required List<PhotoItem> Function() itemsOf,
      required String? Function() selectedIdOf,
    }) {
      final messages = <StatusMessage>[];
      final coordinator = RenameCoordinator(
        statusStore: statusStore,
        itemsOf: itemsOf,
        dirOf: () => tempDir,
        selectedIdOf: selectedIdOf,
        readMetadata: (its, {onProgress, isCancelled}) async => {
          for (final item in its)
            item.id: ExifMetadata(captureDate: DateTime(2026, 4, 7, 9, 3, 5)),
        },
        showStatus: messages.add,
        reloadFolder: (d, {targetSelectionId}) async {},
        notify: () {},
        pauseFileReads: () async {},
        resumeFileReads: () {},
        remapIds: (_) {},
      );
      return (coordinator: coordinator, messages: messages);
    }

    Future<Map<String, dynamic>> readStatusJson() async {
      final file = PhotoStatusStore().statusFileFor(tempDir);
      return json.decode(await file.readAsString()) as Map<String, dynamic>;
    }

    test('TC-709 a failed rename keeps its mark under the ORIGINAL id',
        () async {
      await File(p.join(tempDir.path, 'A.JPG')).writeAsBytes(<int>[1]);
      await File(p.join(tempDir.path, 'B.JPG')).writeAsBytes(<int>[1]);

      final statusStore = PhotoStatusStore();
      final items = [
        PhotoItem(
          id: 'A',
          files: [File(p.join(tempDir.path, 'A.JPG'))],
          status: PhotoStatus.starred,
        ),
        PhotoItem(
          id: 'B',
          files: [File(p.join(tempDir.path, 'B.JPG'))],
          status: PhotoStatus.trashed,
        ),
      ];
      await statusStore.saveStatuses(tempDir, items);

      // Both items render the same name, so A takes it and B is planned onto
      // '<name>-1.JPG'. The blocker has to appear AFTER planning (planning
      // reads the directory and would simply route B around anything already
      // there), so it is created from the first progress callback -- i.e.
      // once A has landed and B has not yet been attempted. A non-empty
      // directory at B's destination makes B's rename, and only B's, throw.
      final messages = <StatusMessage>[];
      final coordinator = RenameCoordinator(
        statusStore: statusStore,
        itemsOf: () => items,
        dirOf: () => tempDir,
        selectedIdOf: () => 'A',
        readMetadata: (its, {onProgress, isCancelled}) async => {
          for (final item in its)
            item.id: ExifMetadata(captureDate: DateTime(2026, 4, 7, 9, 3, 5)),
        },
        showStatus: (message) {
          messages.add(message);
          if (message.actionLabel == '取消') {
            final blocked = Directory(
              p.join(tempDir.path, '2026-04-07-09-03-05-1.JPG'),
            );
            if (!blocked.existsSync()) {
              blocked.createSync();
              File(p.join(blocked.path, 'x')).writeAsStringSync('x');
            }
          }
        },
        reloadFolder: (d, {targetSelectionId}) async {},
        notify: () {},
        pauseFileReads: () async {},
        resumeFileReads: () {},
        remapIds: (_) {},
      );
      var lastRenamingFailed = 0;
      coordinator.progress.addListener(() {
        final failedSoFar = coordinator.progress.value!.failedSoFar;
        if (coordinator.progress.value!.phase == RenamePhase.renaming) {
          lastRenamingFailed = failedSoFar;
        }
      });
      await coordinator.renameByExif(
        const RenameRule(RenameRule.kDefaultTemplate),
        isCustom: false,
      );
      // B's failure is counted live, before the batch completes.
      expect(lastRenamingFailed, 1);

      final map = await readStatusJson();
      // B is still called B on disk; its trash mark must still be keyed 'B'.
      expect(File(p.join(tempDir.path, 'B.JPG')).existsSync(), isTrue);
      expect(map['B'], 'trashed',
          reason: 'a mark was remapped to a name that never landed: $map');

      // ...and the user is told WHICH file failed, not just a count.
      expect(messages.last.text, contains('失敗'));
      expect(messages.last.text, contains('B'));
    });

    test('TC-710 cancelling mid-batch leaves the untouched items\' marks '
        'under their original ids', () async {
      for (final name in ['A', 'B']) {
        await File(p.join(tempDir.path, '$name.JPG')).writeAsBytes(<int>[1]);
      }

      final statusStore = PhotoStatusStore();
      final items = [
        PhotoItem(
          id: 'A',
          files: [File(p.join(tempDir.path, 'A.JPG'))],
          status: PhotoStatus.starred,
        ),
        PhotoItem(
          id: 'B',
          files: [File(p.join(tempDir.path, 'B.JPG'))],
          status: PhotoStatus.starred,
        ),
      ];
      await statusStore.saveStatuses(tempDir, items);

      late final RenameCoordinator coordinator;
      coordinator = RenameCoordinator(
        statusStore: statusStore,
        itemsOf: () => items,
        dirOf: () => tempDir,
        selectedIdOf: () => 'A',
        readMetadata: (its, {onProgress, isCancelled}) async => {
          for (final item in its)
            item.id: ExifMetadata(captureDate: DateTime(2026, 4, 7, 9, 3, 5)),
        },
        // The real cancel button fires from the progress status message.
        showStatus: (message) {
          if (message.actionLabel == '取消') coordinator.cancelRename();
        },
        reloadFolder: (d, {targetSelectionId}) async {},
        notify: () {},
        pauseFileReads: () async {},
        resumeFileReads: () {},
        remapIds: (_) {},
      );

      await coordinator.renameByExif(
        const RenameRule(RenameRule.kDefaultTemplate),
        isCustom: false,
      );

      final map = await readStatusJson();
      final onDisk = tempDir
          .listSync()
          .map((e) => p.basenameWithoutExtension(e.path))
          .where((n) => !n.startsWith('.'))
          .toSet();
      // Every id that still exists on disk must still carry its mark.
      for (final id in onDisk) {
        expect(map[id], 'starred',
            reason: 'mark lost for $id after cancel; status=$map disk=$onDisk');
      }
    });

    // -----------------------------------------------------------------
    // F2 / AC3: undo remapped marks from an IN-MEMORY map, so after a
    // restart (fresh coordinator) undo renamed the files back but left
    // every mark keyed to the abandoned new names.
    // -----------------------------------------------------------------
    test('TC-711 undo after a restart remaps marks from the journal',
        () async {
      await File(p.join(tempDir.path, 'A.JPG')).writeAsBytes(<int>[1]);

      final statusStore = PhotoStatusStore();
      var items = [
        PhotoItem(
          id: 'A',
          files: [File(p.join(tempDir.path, 'A.JPG'))],
          status: PhotoStatus.starred,
        ),
      ];
      await statusStore.saveStatuses(tempDir, items);

      final first = buildCoordinator(
        statusStore: statusStore,
        itemsOf: () => items,
        selectedIdOf: () => 'A',
      );
      await first.coordinator.renameByExif(
        const RenameRule(RenameRule.kDefaultTemplate),
        isCustom: false,
      );
      expect((await readStatusJson())['2026-04-07-09-03-05'], 'starred');

      // Simulate a restart: a brand new coordinator AND store, with no
      // memory of the batch -- exactly what the user gets after quitting.
      items = [
        PhotoItem(
          id: '2026-04-07-09-03-05',
          files: [File(p.join(tempDir.path, '2026-04-07-09-03-05.JPG'))],
          status: PhotoStatus.starred,
        ),
      ];
      final restarted = buildCoordinator(
        statusStore: PhotoStatusStore(),
        itemsOf: () => items,
        selectedIdOf: () => '2026-04-07-09-03-05',
      );

      await restarted.coordinator.undoRename();

      expect(File(p.join(tempDir.path, 'A.JPG')).existsSync(), isTrue);
      final map = await readStatusJson();
      expect(map['A'], 'starred',
          reason: 'undo restored the filename but not the mark key: $map');
      expect(map.containsKey('2026-04-07-09-03-05'), isFalse);
    });

    // -----------------------------------------------------------------
    // SF-3: real-filesystem exercise of the refusal logic (26db896,
    // rename_service.dart:238-255) through `undoLastRename`, driven via the
    // coordinator's public undoRename() so the whole seam -- journal replay,
    // refusal, status remap and message -- is proven end to end.
    // -----------------------------------------------------------------
    test('TC-729 real filesystem: undo refuses to overwrite an unrelated '
        'file occupying an original name; other entries still undo',
        () async {
      for (final name in ['A', 'B', 'C']) {
        await File(p.join(tempDir.path, '$name.JPG')).writeAsBytes(<int>[1]);
      }

      final statusStore = PhotoStatusStore();
      var items = [
        PhotoItem(id: 'A', files: [File(p.join(tempDir.path, 'A.JPG'))]),
        PhotoItem(id: 'B', files: [File(p.join(tempDir.path, 'B.JPG'))]),
        PhotoItem(id: 'C', files: [File(p.join(tempDir.path, 'C.JPG'))]),
      ];

      final dates = {
        'A': DateTime(2026, 4, 7, 9, 3, 5),
        'B': DateTime(2026, 4, 7, 9, 3, 6),
        'C': DateTime(2026, 4, 7, 9, 3, 7),
      };
      final firstCoordinator = RenameCoordinator(
        statusStore: statusStore,
        itemsOf: () => items,
        dirOf: () => tempDir,
        selectedIdOf: () => 'A',
        readMetadata: (its, {onProgress, isCancelled}) async => {
          for (final item in its) item.id: ExifMetadata(captureDate: dates[item.id]!),
        },
        showStatus: (_) {},
        reloadFolder: (d, {targetSelectionId}) async {},
        notify: () {},
        pauseFileReads: () async {},
        resumeFileReads: () {},
        remapIds: (_) {},
      );
      await firstCoordinator.renameByExif(
        const RenameRule(RenameRule.kDefaultTemplate),
        isCustom: false,
      );

      final renamedNames = tempDir
          .listSync()
          .map((e) => p.basename(e.path))
          .where((n) => !n.startsWith('.'))
          .toSet();
      expect(renamedNames, {
        '2026-04-07-09-03-05.JPG',
        '2026-04-07-09-03-06.JPG',
        '2026-04-07-09-03-07.JPG',
      });

      // Occupy B's original name with an unrelated file's content -- this is
      // the real-filesystem trigger for the refusal branch in
      // `_refuseIfOverwritingOtherFile` (rename_service.dart:306-...): `to`
      // (B.JPG) now resolves to a canonical path different from `from`
      // (2026-04-07-09-03-06.JPG).
      final occupyingContent = <int>[42, 42, 42, 42];
      await File(p.join(tempDir.path, 'B.JPG')).writeAsBytes(occupyingContent);

      items = [
        PhotoItem(
          id: '2026-04-07-09-03-05',
          files: [File(p.join(tempDir.path, '2026-04-07-09-03-05.JPG'))],
        ),
        PhotoItem(
          id: '2026-04-07-09-03-06',
          files: [File(p.join(tempDir.path, '2026-04-07-09-03-06.JPG'))],
        ),
        PhotoItem(
          id: '2026-04-07-09-03-07',
          files: [File(p.join(tempDir.path, '2026-04-07-09-03-07.JPG'))],
        ),
      ];
      final second = buildCoordinator(
        statusStore: statusStore,
        itemsOf: () => items,
        selectedIdOf: () => null,
      );

      await second.coordinator.undoRename();

      // (a) the refused entry is reported as a failure, not silently
      // overwritten -- its message names the entry.
      final lastMessage = second.messages.last;
      expect(lastMessage.text, contains('失敗'));
      expect(lastMessage.text, contains('2026-04-07-09-03-06'));

      // (b) the occupying file's content is intact -- refusal, not overwrite.
      expect(
        await File(p.join(tempDir.path, 'B.JPG')).readAsBytes(),
        occupyingContent,
      );
      // The renamed file that WOULD have been moved onto B.JPG is still
      // there under its post-rename name, since the move never happened.
      expect(
        File(p.join(tempDir.path, '2026-04-07-09-03-06.JPG')).existsSync(),
        isTrue,
      );

      // (c) the other two entries undid successfully.
      expect(File(p.join(tempDir.path, 'A.JPG')).existsSync(), isTrue);
      expect(File(p.join(tempDir.path, 'C.JPG')).existsSync(), isTrue);
      expect(
        File(p.join(tempDir.path, '2026-04-07-09-03-05.JPG')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(tempDir.path, '2026-04-07-09-03-07.JPG')).existsSync(),
        isFalse,
      );
    });

    // -----------------------------------------------------------------
    // Rename speed-up D1/D4: the file-read pause covers only the moves,
    // stat runs only for photos with no capture date, and progress is
    // pushed through `progress` phase by phase.
    // -----------------------------------------------------------------

    const rule = RenameRule(RenameRule.kDefaultTemplate);

    Future<List<PhotoItem>> twoPhotos() async {
      for (final name in ['A', 'B']) {
        await File(p.join(tempDir.path, '$name.JPG')).writeAsBytes(<int>[1]);
      }
      return [
        PhotoItem(id: 'A', files: [File(p.join(tempDir.path, 'A.JPG'))]),
        PhotoItem(id: 'B', files: [File(p.join(tempDir.path, 'B.JPG'))]),
      ];
    }

    final dates = {
      'A': DateTime(2026, 4, 7, 9, 3, 5),
      'B': DateTime(2026, 4, 7, 9, 3, 6),
    };

    ({RenameCoordinator coordinator, List<String> events, List<RenameProgress> seen})
    instrumented(
      List<PhotoItem> items, {
      Map<String, DateTime?>? captureDates,
      void Function(RenameCoordinator c, RenameProgress p)? onProgressSeen,
    }) {
      final events = <String>[];
      final seen = <RenameProgress>[];
      late final RenameCoordinator coordinator;
      coordinator = RenameCoordinator(
        statusStore: PhotoStatusStore(),
        itemsOf: () => items,
        dirOf: () => tempDir,
        selectedIdOf: () => null,
        readMetadata: (its, {onProgress, isCancelled}) async {
          events.add('read');
          for (var i = 0; i < its.length; i++) {
            onProgress?.call(i + 1, its.length);
          }
          return {
            for (final item in its)
              item.id: ExifMetadata(
                captureDate: (captureDates ?? dates)[item.id],
              ),
          };
        },
        showStatus: (_) {},
        reloadFolder: (d, {targetSelectionId}) async {},
        notify: () {},
        pauseFileReads: () async {
          events.add('pause');
        },
        resumeFileReads: () {},
        remapIds: (_) {},
        statFile: (file) {
          events.add('stat');
          return file.stat();
        },
      );
      coordinator.progress.addListener(() {
        final value = coordinator.progress.value!;
        seen.add(value);
        if (value.phase == RenamePhase.renaming && value.done == 1) {
          events.add('renamed');
        }
        onProgressSeen?.call(coordinator, value);
      });
      return (coordinator: coordinator, events: events, seen: seen);
    }

    List<RenamePhase> phasesOf(List<RenameProgress> seen) {
      final phases = <RenamePhase>[];
      for (final value in seen) {
        if (phases.isEmpty || phases.last != value.phase) {
          phases.add(value.phase);
        }
      }
      return phases;
    }

    test('metadata is read before the file-read pause, and the pause comes '
        'before the first rename', () async {
      final run = instrumented(await twoPhotos());
      await run.coordinator.renameByExif(rule, isCustom: false);
      expect(run.events, ['read', 'pause', 'renamed']);
    });

    test('no stat call when every photo has a capture date', () async {
      final run = instrumented(await twoPhotos());
      await run.coordinator.renameByExif(rule, isCustom: false);
      expect(run.events.where((e) => e == 'stat'), isEmpty);
    });

    test('only the photo with no capture date is stat-ed', () async {
      final run = instrumented(
        await twoPhotos(),
        captureDates: {'A': dates['A'], 'B': null},
      );
      await run.coordinator.renameByExif(rule, isCustom: false);
      expect(run.events.where((e) => e == 'stat').length, 1);
    });

    test('progress runs readingMetadata -> planning -> renaming -> finishing '
        '-> completed with a matching result', () async {
      final run = instrumented(await twoPhotos());
      await run.coordinator.renameByExif(rule, isCustom: false);

      expect(phasesOf(run.seen), [
        RenamePhase.readingMetadata,
        RenamePhase.planning,
        RenamePhase.renaming,
        RenamePhase.finishing,
        RenamePhase.completed,
      ]);
      for (var i = 1; i < run.seen.length; i++) {
        final prev = run.seen[i - 1];
        final cur = run.seen[i];
        if (prev.phase == cur.phase) {
          expect(cur.done, greaterThanOrEqualTo(prev.done),
              reason: 'done went backwards in ${cur.phase}');
        }
      }
      final renaming =
          run.seen.where((v) => v.phase == RenamePhase.renaming).last;
      expect(renaming.done, 2);
      expect(renaming.total, 2);
      expect(renaming.newName, '2026-04-07-09-03-06');

      final result = run.coordinator.progress.value!.result!;
      expect(result.renamedCount, 2);
      expect(result.failures, isEmpty);
      expect(result.cancelled, isFalse);
      expect(result.nothingToRename, isFalse);
      expect(result.error, isNull);
    });

    for (final cancelPhase in [
      RenamePhase.readingMetadata,
      RenamePhase.planning,
    ]) {
      test('cancel during ${cancelPhase.name} touches no file', () async {
        final run = instrumented(
          await twoPhotos(),
          onProgressSeen: (c, value) {
            if (value.phase == cancelPhase) c.cancelRename();
          },
        );
        await run.coordinator.renameByExif(rule, isCustom: false);

        expect(run.events, isNot(contains('pause')));
        expect(File(p.join(tempDir.path, 'A.JPG')).existsSync(), isTrue);
        expect(File(p.join(tempDir.path, 'B.JPG')).existsSync(), isTrue);
        final result = run.coordinator.progress.value!.result!;
        expect(result.cancelled, isTrue);
        expect(result.renamedCount, 0);
      });
    }

    test('undo progress runs renaming -> finishing -> completed', () async {
      final run = instrumented(await twoPhotos());
      await run.coordinator.renameByExif(rule, isCustom: false);
      run.seen.clear();

      await run.coordinator.undoRename();

      expect(phasesOf(run.seen), [
        RenamePhase.renaming,
        RenamePhase.finishing,
        RenamePhase.completed,
      ]);
      final result = run.coordinator.progress.value!.result!;
      expect(result.error, isNull);
      expect(result.renamedCount, 2);
      expect(File(p.join(tempDir.path, 'A.JPG')).existsSync(), isTrue);
    });

    test('a second undo or a rename started while an undo runs does not '
        'start', () async {
      final run = instrumented(await twoPhotos());
      await run.coordinator.renameByExif(rule, isCustom: false);
      run.events.clear();

      final first = run.coordinator.undoRename();
      final second = run.coordinator.undoRename();
      final rename = run.coordinator.renameByExif(rule, isCustom: false);
      await Future.wait([first, second, rename]);

      // One pause = one batch ran. A rename would also add 'read'.
      expect(run.events.where((e) => e == 'pause' || e == 'read'), ['pause'],
          reason: 'only the first undo may run: ${run.events}');
      expect(run.coordinator.progress.value!.result!.renamedCount, 2);
    });

    test('undo with no journal still publishes a fresh completed result',
        () async {
      final run = instrumented(await twoPhotos());
      await run.coordinator.undoRename();
      final value = run.coordinator.progress.value!;
      expect(value.phase, RenamePhase.completed);
      expect(value.result!.error, kNoUndoJournalMessage);
    });
  });

  group('RenameCoordinator remap call', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp('halcyon_rename_remap_');
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    /// [events] records remap maps and reloads in call order. [onStatus]
    /// lets a test act between planning and the first file move.
    RenameCoordinator build(
      List<PhotoItem> items,
      List<Object> events, {
      void Function(StatusMessage message)? onStatus,
    }) => RenameCoordinator(
      statusStore: PhotoStatusStore(),
      itemsOf: () => items,
      dirOf: () => tempDir,
      selectedIdOf: () => items.first.id,
      readMetadata: (its, {onProgress, isCancelled}) async => {
        for (final item in its)
          item.id: ExifMetadata(captureDate: DateTime(2026, 4, 7, 9, 3, 5)),
      },
      showStatus: onStatus ?? (_) {},
      reloadFolder: (d, {targetSelectionId}) async => events.add('reload'),
      notify: () {},
      pauseFileReads: () async {},
      resumeFileReads: () {},
      remapIds: (map) => events.add(Map.of(map)),
    );

    PhotoItem item(String id) =>
        PhotoItem(id: id, files: [File(p.join(tempDir.path, '$id.JPG'))]);

    test('rename and undo remap their id maps before the reload', () async {
      await File(p.join(tempDir.path, 'A.JPG')).writeAsBytes(<int>[1]);
      final events = <Object>[];
      final coordinator = build([item('A')], events);

      await coordinator.renameByExif(
        const RenameRule(RenameRule.kDefaultTemplate),
        isCustom: false,
      );
      expect(events, [
        {'A': '2026-04-07-09-03-05'},
        'reload',
      ]);

      events.clear();
      await coordinator.undoRename();
      expect(events, [
        {'2026-04-07-09-03-05': 'A'},
        'reload',
      ]);
    });

    test('a refused rename is not remapped; only the landed one is', () async {
      await File(p.join(tempDir.path, 'A.JPG')).writeAsBytes(<int>[1]);
      await File(p.join(tempDir.path, 'B.JPG')).writeAsBytes(<int>[1]);
      final events = <Object>[];
      // A takes the rendered name, B is planned onto '<name>-1.JPG'. A
      // non-empty directory created there after A lands makes B's move throw.
      final coordinator = build(
        [item('A'), item('B')],
        events,
        onStatus: (message) {
          if (message.actionLabel != '取消') return;
          final blocked = Directory(
            p.join(tempDir.path, '2026-04-07-09-03-05-1.JPG'),
          );
          if (!blocked.existsSync()) {
            blocked.createSync();
            File(p.join(blocked.path, 'x')).writeAsStringSync('x');
          }
        },
      );

      await coordinator.renameByExif(
        const RenameRule(RenameRule.kDefaultTemplate),
        isCustom: false,
      );
      expect(events, [
        {'A': '2026-04-07-09-03-05'},
        'reload',
      ]);
    });
  });
}
