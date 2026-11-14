import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/models/rename_rule.dart';
import 'package:halcyon_flutter/services/rename/rename_service.dart';
import 'package:path/path.dart' as p;
import '../../support/temp_dirs.dart';

void main() {
  const dir = '/photos';
  final mtime = DateTime(2020, 1, 2, 3, 4, 5);

  PhotoItem item(String id, List<String> names) => PhotoItem(
    id: id,
    files: names.map((n) => File(p.join(dir, n))).toList(),
  );

  ExifMetadata at(DateTime d) => ExifMetadata(captureDate: d, camera: 'X-T5');

  List<RenamePlan> plan(
    List<PhotoItem> items, {
    required Map<String, ExifMetadata?> metadata,
    String template = RenameRule.kDefaultTemplate,
    Set<String> existing = const {},
  }) {
    return planRenames(
      items: items,
      metadata: metadata,
      fileModified: {for (final i in items) i.id: mtime},
      rule: RenameRule(template),
      existingNames: existing,
    );
  }

  test('TC-031 sibling RAW + JPG get the same new base', () {
    final plans = plan(
      [item('DSC_0431', ['DSC_0431.NEF', 'DSC_0431.JPG'])],
      metadata: {'DSC_0431': at(DateTime(2026, 4, 7, 9, 3, 5))},
      existing: {'DSC_0431.NEF', 'DSC_0431.JPG', '._DSC_0431.NEF'},
    );

    expect(plans.single.newId, '2026-04-07-09-03-05');
    // Photo files only: the NEF's `._` companion is moved at apply time by
    // `moveSidecarAfterPhoto`, after the whole group landed.
    expect(plans.single.moves.map((m) => p.basename(m.to)), [
      '2026-04-07-09-03-05.NEF',
      '2026-04-07-09-03-05.JPG',
    ]);
    expect(plans.single.moves.first.from, p.join(dir, 'DSC_0431.NEF'));
  });

  test('TC-033 collision without {seq} falls back to -1/-2', () {
    final shot = DateTime(2026, 4, 7, 9, 3, 5);
    final plans = plan(
      [
        item('A', ['A.JPG']),
        item('B', ['B.JPG']),
        item('C', ['C.JPG']),
      ],
      metadata: {'A': at(shot), 'B': at(shot), 'C': at(shot)},
    );

    expect(plans.map((x) => x.newId), [
      '2026-04-07-09-03-05',
      '2026-04-07-09-03-05-1',
      '2026-04-07-09-03-05-2',
    ]);
  });

  test('TC-034 a name already in the folder is never reused', () {
    final plans = plan(
      [item('A', ['A.JPG'])],
      metadata: {'A': at(DateTime(2026, 4, 7, 9, 3, 5))},
      existing: {'A.JPG', '2026-04-07-09-03-05.JPG'},
    );

    expect(plans.single.newId, '2026-04-07-09-03-05-1');
  });

  test('seq follows id order whatever the scan order, and suffixes skip '
      'taken names without restarting', () {
    // Scan order c, a, b; {camera} gives all three the same name.
    final items = [for (final id in ['c', 'a', 'b']) item(id, ['$id.JPG'])];
    final meta = {for (final i in items) i.id: at(DateTime(2026, 1, 1))};
    final seqPlans = plan(items, metadata: meta, template: '{seq}');
    expect(
      {for (final pl in seqPlans) pl.oldId: pl.newId},
      {'a': '1', 'b': '2', 'c': '3'},
    );

    final plans = plan(
      items,
      metadata: meta,
      template: '{camera}',
      existing: {'X-T5.JPG', 'X-T5-2.JPG'},
    );
    expect(plans.map((pl) => pl.newId), ['X-T5-1', 'X-T5-3', 'X-T5-4']);
  });

  test('TC-035 an item already named correctly produces no moves', () {
    final plans = plan(
      [item('2026-04-07-09-03-05', ['2026-04-07-09-03-05.JPG'])],
      metadata: {'2026-04-07-09-03-05': at(DateTime(2026, 4, 7, 9, 3, 5))},
      existing: {'2026-04-07-09-03-05.JPG'},
    );

    expect(plans, isEmpty);
  });

  group('apply + undo', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('halcyon_rename_test_');
    });


    Future<File> touch(String name) async {
      final f = File(p.join(tempDir.path, name));
      await f.writeAsString(name);
      return f;
    }

    RenamePlan planFor(String oldBase, String newBase, List<String> exts) {
      return RenamePlan(
        oldId: oldBase,
        newId: newBase,
        moves: [
          for (final ext in exts)
            RenameMove(
              from: p.join(tempDir.path, '$oldBase$ext'),
              to: p.join(tempDir.path, '$newBase$ext'),
            ),
        ],
      );
    }

    test('TC-038 undo restores every original name and drops the log',
        () async {
      await touch('A.NEF');
      await touch('B.JPG');
      await applyRenames(
        [planFor('A', 'new-A', ['.NEF']), planFor('B', 'new-B', ['.JPG'])],
        tempDir,
      );

      final outcome = await undoLastRename(tempDir);

      expect(outcome.renamedCount, 2);
      expect(File(p.join(tempDir.path, 'A.NEF')).existsSync(), isTrue);
      expect(File(p.join(tempDir.path, 'B.JPG')).existsSync(), isTrue);
      expect(File(p.join(tempDir.path, 'new-A.NEF')).existsSync(), isFalse);
      expect(
        File(p.join(tempDir.path, kRenameLogName)).existsSync(),
        isFalse,
      );
    });

    test('TC-039 a missing source is a failure, not an aborted batch',
        () async {
      await touch('B.JPG');

      final outcome = await applyRenames(
        [planFor('A', 'new-A', ['.NEF']), planFor('B', 'new-B', ['.JPG'])],
        tempDir,
      );

      expect(outcome.renamedCount, 1);
      expect(outcome.failures, hasLength(1));
      expect(outcome.failures.single.name, contains('A.NEF'));
      expect(File(p.join(tempDir.path, 'new-B.JPG')).existsSync(), isTrue);
    });

    test('TC-040 cancel stops the batch and leaves a replayable log',
        () async {
      await touch('A.JPG');
      await touch('B.JPG');
      var seen = 0;

      final outcome = await applyRenames(
        [planFor('A', 'new-A', ['.JPG']), planFor('B', 'new-B', ['.JPG'])],
        tempDir,
        isCancelled: () => seen++ > 0,
      );

      expect(outcome.cancelled, isTrue);
      expect(outcome.renamedCount, 1);
      expect(File(p.join(tempDir.path, 'new-A.JPG')).existsSync(), isTrue);
      expect(File(p.join(tempDir.path, 'B.JPG')).existsSync(), isTrue);

      await undoLastRename(tempDir);
      expect(File(p.join(tempDir.path, 'A.JPG')).existsSync(), isTrue);
    });

    test('TC-211 a malformed journal line does not block the undo', () async {
      final renamed = File(p.join(tempDir.path, 'NEW_0001.jpg'));
      await renamed.writeAsString('x');

      await File(p.join(tempDir.path, kRenameLogName)).writeAsString(
        '${json.encode({'from': p.join(tempDir.path, 'OLD_0001.jpg'), 'to': renamed.path})}\n'
        'this is not json\n',
      );

      final outcome = await undoLastRename(tempDir);

      expect(outcome.renamedCount, 1);
      expect(outcome.failures, hasLength(1));
      expect(outcome.failures.single.reason, contains('malformed'));
      expect(await File(p.join(tempDir.path, 'OLD_0001.jpg')).exists(), isTrue);
      expect(await File(p.join(tempDir.path, kRenameLogName)).exists(), isFalse);
    });

    // -------------------------------------------------------------------
    // F1 / AC2: the outcome must describe what LANDED, not what was
    // intended, so the caller can remap persisted marks off the outcome.
    // -------------------------------------------------------------------

    test('TC-700 idMap contains only the plans that actually landed',
        () async {
      await touch('B.JPG');

      final outcome = await applyRenames(
        [planFor('A', 'new-A', ['.NEF']), planFor('B', 'new-B', ['.JPG'])],
        tempDir,
      );

      expect(outcome.idMap, {'B': 'new-B'});
      expect(outcome.partialIdMap, isEmpty);
    });

    test('TC-701 a cancelled batch reports only the pre-cancel renames',
        () async {
      await touch('A.JPG');
      await touch('B.JPG');
      var seen = 0;

      final outcome = await applyRenames(
        [planFor('A', 'new-A', ['.JPG']), planFor('B', 'new-B', ['.JPG'])],
        tempDir,
        isCancelled: () => seen++ > 0,
      );

      expect(outcome.cancelled, isTrue);
      expect(outcome.idMap, {'A': 'new-A'});
    });

    test('TC-702 a half-applied plan is reported as partial, not as applied',
        () async {
      // The .NEF moves; the .JPG cannot, because its destination is a
      // non-empty directory. The item therefore exists under BOTH ids.
      await touch('A.NEF');
      await touch('A.JPG');
      await Directory(p.join(tempDir.path, 'new-A.JPG')).create();
      await File(p.join(tempDir.path, 'new-A.JPG', 'blocker')).writeAsString('x');

      final outcome = await applyRenames(
        [planFor('A', 'new-A', ['.NEF', '.JPG'])],
        tempDir,
      );

      expect(outcome.renamedCount, 0);
      expect(outcome.failures, hasLength(1));
      expect(outcome.idMap, isEmpty);
      expect(outcome.partialIdMap, {'A': 'new-A'});
      expect(File(p.join(tempDir.path, 'new-A.NEF')).existsSync(), isTrue);
      expect(File(p.join(tempDir.path, 'A.JPG')).existsSync(), isTrue);
    });

    // Reproduces the user's "the displayed photo always fails" report on a
    // macOS exFAT volume: the kernel moves `._X.JPG` together with `X.JPG`,
    // so the planner's own move of that sidecar found no source (errno 2),
    // the plan was booked as failed and the NEF after it never moved.
    // Evidence: docs/logs/2026-11-14/exif-rename/findings-logic.md.
    test('a sidecar the OS already moved with its photo does not fail the '
        'group', () async {
      await touch('DSC_0003.JPG');
      await touch('DSC_0003.NEF');
      await touch('._DSC_0003.JPG');

      // Mimics the macOS exFAT kernel: a photo rename carries its `._` file.
      Future<void> kernelCarry(String from, String to) async {
        await File(from).rename(to);
        final sidecar = File(p.join(p.dirname(from), '._${p.basename(from)}'));
        if (sidecar.existsSync()) {
          await sidecar.rename(p.join(p.dirname(to), '._${p.basename(to)}'));
        }
      }

      final plans = planRenames(
        items: [
          PhotoItem(
            id: 'DSC_0003',
            files: [
              File(p.join(tempDir.path, 'DSC_0003.JPG')),
              File(p.join(tempDir.path, 'DSC_0003.NEF')),
            ],
          ),
        ],
        metadata: {'DSC_0003': at(DateTime(2026, 4, 7, 9, 3, 2))},
        fileModified: {'DSC_0003': mtime},
        rule: const RenameRule(RenameRule.kDefaultTemplate),
        existingNames: {
          for (final e in tempDir.listSync()) p.basename(e.path),
        },
      );
      final outcome = await applyRenames(
        plans,
        tempDir,
        renameFile: kernelCarry,
      );

      const newId = '2026-04-07-09-03-02';
      expect(outcome.failures, isEmpty);
      expect(outcome.idMap, {'DSC_0003': newId});
      expect(outcome.partialIdMap, isEmpty);
      final names = tempDir.listSync().map((e) => p.basename(e.path)).toSet();
      expect(names, containsAll(['$newId.JPG', '$newId.NEF', '._$newId.JPG']));
      expect(names, isNot(contains('._DSC_0003.JPG')));
      expect(names, isNot(contains('DSC_0003.NEF')));
      final journal =
          File(p.join(tempDir.path, kRenameLogName)).readAsLinesSync();
      expect(journal, hasLength(2));
    });

    // -------------------------------------------------------------------
    // F2 / AC3: undo must be able to tell its caller which ids it reversed
    // WITHOUT the caller having kept in-memory state from the batch.
    // -------------------------------------------------------------------

    test('TC-703 undo derives its id map from the on-disk journal', () async {
      await touch('A.NEF');
      await touch('A.JPG');
      await touch('B.JPG');
      await applyRenames(
        [planFor('A', 'new-A', ['.NEF', '.JPG']), planFor('B', 'new-B', ['.JPG'])],
        tempDir,
      );

      final outcome = await undoLastRename(tempDir);

      expect(outcome.idMap, {'new-A': 'A', 'new-B': 'B'});
    });
  });

  // ---------------------------------------------------------------------
  // AC4: planRenames must not plan a rename onto a name that differs from
  // an existing one only in case. exFAT (the user's photo volume) and APFS
  // are both case-insensitive, and File.rename silently REPLACES the
  // destination -- that is unrecoverable photo loss, not a failed item.
  // Evidence: a scratch filesystem probe (not retained), run on an external volume.
  // ---------------------------------------------------------------------
  test('TC-704 planRenames treats a case-only difference from an existing '
      'file as a collision', () {
    final plans = planRenames(
      items: [
        PhotoItem(id: 'a1', files: [File('/photos/a1.JPG')]),
      ],
      metadata: const {},
      fileModified: {'a1': DateTime(2026, 1, 2, 3, 4, 5)},
      rule: const RenameRule('target'),
      // TARGET.JPG is a DIFFERENT photo that is not being renamed.
      existingNames: {'a1.JPG', 'TARGET.JPG'},
    );

    // Planning a1 -> target.JPG would, on a case-insensitive volume,
    // silently overwrite TARGET.JPG.
    expect(plans.single.newId, isNot(equalsIgnoringCase('target')));
    expect(plans.single.newId, 'target-1');
  });

  test('TC-705 planRenames does not hand two items names differing only in '
      'case from EACH OTHER', () {
    // Distinct from TC-704: there the clash is with a file already in the
    // folder (the `existingNames` seed), here it is between two members of
    // this very batch (the `taken` accumulator). Two cameras reported with
    // different capitalisation is all it takes, and the second rename would
    // silently replace the first on a case-insensitive volume.
    final plans = planRenames(
      items: [
        PhotoItem(id: 'a1', files: [File('/photos/a1.JPG')]),
        PhotoItem(id: 'a2', files: [File('/photos/a2.JPG')]),
      ],
      metadata: {
        'a1': const ExifMetadata(camera: 'X-T5'),
        'a2': const ExifMetadata(camera: 'x-t5'),
      },
      fileModified: {
        'a1': DateTime(2026, 1, 2, 3, 4, 5),
        'a2': DateTime(2026, 1, 2, 3, 4, 5),
      },
      rule: const RenameRule('{camera}'),
      existingNames: {'a1.JPG', 'a2.JPG'},
    );

    expect(plans, hasLength(2));
    final targets = [for (final plan in plans) plan.newId.toLowerCase()];
    expect(targets.toSet(), hasLength(targets.length),
        reason: 'two plans land on the same name once case is folded: '
            '${plans.map((plan) => plan.newId).toList()}');
  });

  // ---------------------------------------------------------------------
  // Round-1 review should-fix 1. The case fold that TC-704/TC-705 protect
  // reads `existingNames`, which the coordinator seeds from `dir.listSync()`
  // -- so it contains the item's OWN filename. A rule that only changes
  // capitalisation therefore collided with the very file it was renaming and
  // took a `-1` suffix, instead of renaming in place.
  // ---------------------------------------------------------------------
  test('TC-720 planRenames treats a case-only rename of an item onto its own '
      'name as a plain rename, not a self-collision', () {
    final plans = planRenames(
      items: [
        PhotoItem(id: 'IMG_001', files: [File('/photos/IMG_001.JPG')]),
      ],
      metadata: const {},
      fileModified: {'IMG_001': DateTime(2026, 1, 2, 3, 4, 5)},
      rule: const RenameRule('img_001'),
      // The folder contains exactly this one photo, under its old casing.
      existingNames: {'IMG_001.JPG'},
    );

    // Renaming IMG_001.JPG -> img_001.JPG is a legal in-place rename on both
    // APFS and exFAT. Suffixing it to `img_001-1` corrupts every filename a
    // lower-casing rule touches.
    expect(plans.single.newId, 'img_001');
    expect(p.basename(plans.single.moves.single.to), 'img_001.JPG');
  });

  test('TC-721 planRenames still suffixes when the case clash is with a '
      'DIFFERENT file', () {
    // Guards the TC-720 exemption from being over-broad: the self-fold
    // escape must not fire when the folded name is contributed by another
    // photo in the folder.
    final plans = planRenames(
      items: [
        PhotoItem(id: 'IMG_001', files: [File('/photos/IMG_001.JPG')]),
      ],
      metadata: const {},
      fileModified: {'IMG_001': DateTime(2026, 1, 2, 3, 4, 5)},
      rule: const RenameRule('target'),
      existingNames: {'IMG_001.JPG', 'TARGET.JPG'},
    );

    expect(plans.single.newId, 'target-1');
  });

  // ---------------------------------------------------------------------
  // Round-1 review should-fix 3. fskit can complete a rename and still report
  // EIO; the retry then throws ENOENT (not transient), the plan was recorded
  // as a failure, and because it reached neither idMap nor partialIdMap the
  // photo's stars/trash marks were orphaned and then deleted by the next
  // scan's stale-key cleanup -- with the file itself sitting happily under
  // its new name. F1 data loss, re-entered through the retry.
  // ---------------------------------------------------------------------
  group('verify-on-error', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('halcyon_rename_verify_');
    });


    test('TC-722 a rename that lands on disk but reports a transient error is '
        'recorded as applied, so its marks are remapped', () async {
      final from = p.join(tempDir.path, 'A.JPG');
      final to = p.join(tempDir.path, 'new-A.JPG');
      await File(from).writeAsString('photo');

      var attempts = 0;
      Future<void> landsThenLies(String f, String t) async {
        attempts++;
        // Attempt 1: the metadata operation SUCCEEDS on the volume, then the
        // userspace filesystem surfaces EIO anyway.
        if (attempts == 1) {
          await File(f).rename(t);
          throw const FileSystemException(
            'rename failed',
            'A.JPG',
            OSError('Input/output error', 5),
          );
        }
        // Any retry finds the source gone -- ENOENT, not transient, so
        // pre-fix this rethrew and the plan was booked as a failure.
        throw const FileSystemException(
          'rename failed',
          'A.JPG',
          OSError('No such file or directory', 2),
        );
      }

      final outcome = await applyRenames(
        [
          RenamePlan(
            oldId: 'A',
            newId: 'new-A',
            moves: [RenameMove(from: from, to: to)],
          ),
        ],
        tempDir,
        renameFile: landsThenLies,
      );

      // The file really is at its new name.
      expect(await File(to).exists(), isTrue);
      expect(await File(from).exists(), isFalse);
      // ...so the batch must say so, or the marks are orphaned and deleted.
      expect(outcome.failures, isEmpty);
      expect(outcome.renamedCount, 1);
      expect(outcome.idMap, {'A': 'new-A'});
      expect(outcome.partialIdMap, isEmpty);
      // And the move must be journalled, or undo cannot put it back.
      final log = File(p.join(tempDir.path, kRenameLogName));
      expect(await log.readAsLines(), hasLength(1));
    });

    test('TC-723 a rename that never lands is still reported as a failure',
        () async {
      // Guards TC-722 from being over-broad: source still present, so the
      // verify must NOT claim success.
      final from = p.join(tempDir.path, 'B.JPG');
      final to = p.join(tempDir.path, 'new-B.JPG');
      await File(from).writeAsString('photo');

      Future<void> alwaysFails(String f, String t) async {
        throw const FileSystemException(
          'rename failed',
          'B.JPG',
          OSError('Permission denied', 13),
        );
      }

      final outcome = await applyRenames(
        [
          RenamePlan(
            oldId: 'B',
            newId: 'new-B',
            moves: [RenameMove(from: from, to: to)],
          ),
        ],
        tempDir,
        renameFile: alwaysFails,
      );

      expect(outcome.renamedCount, 0);
      expect(outcome.failures, hasLength(1));
      expect(outcome.idMap, isEmpty);
      expect(await File(from).exists(), isTrue);
    });
  });

  // ---------------------------------------------------------------------
  // Round-1 review should-fix 2, resolved as the lead's Option B: the
  // planner's fold is a string comparison and cannot be right on every
  // volume, so the EXECUTOR refuses a move whose destination is a different
  // file, with realpath(3) as the equivalence oracle.
  //
  // The hole is real and was measured on this machine (APFS): writing
  // `café.JPG` NFC and then renaming an unrelated file onto `café.JPG` NFD
  // leaves ONE file holding the WRONG photo, silently.
  // Evidence: docs/logs/2026-09-03/r2/nfd-realfs-probe.txt.
  //
  // These tests INJECT the path probe rather than using the real filesystem.
  // Stated plainly because it matters: a real-FS version would assert
  // nothing on Linux CI, where ext4 is normalization-SENSITIVE, so the
  // destination genuinely would not exist and the guard correctly would not
  // fire. Injecting pins the guard's LOGIC on every platform; the real-FS
  // probe above is what establishes that the injected model matches APFS.
  // ---------------------------------------------------------------------
  group('overwrite guard', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('halcyon_rename_guard_');
    });


    // Byte-distinct on purpose: precomposed U+00E9 vs `e` + combining acute
    // U+0301. If these two literals ever become identical the tests below
    // are vacuous, so TC-726 asserts the difference explicitly.
    const nfcName = 'café.JPG';
    const nfdName = 'café.JPG';

    test('TC-724 a rename onto a normalization-equivalent existing file is '
        'refused, not silently applied', () async {
      final source = p.join(tempDir.path, 'A.JPG');
      final nfcPath = p.join(tempDir.path, nfcName);
      final nfdPath = p.join(tempDir.path, nfdName);

      // A volume that is normalization-insensitive, as APFS is: both
      // spellings resolve to the one file that is really there (the NFC one).
      Future<String?> apfsLike(String path) async {
        final base = p.basename(path);
        if (base == nfcName || base == nfdName) return nfcPath;
        if (base == 'A.JPG') return source;
        return null;
      }

      var renameCalls = 0;
      Future<void> countingRename(String f, String t) async {
        renameCalls++;
      }

      final outcome = await applyRenames(
        [
          RenamePlan(
            oldId: 'A',
            newId: p.basenameWithoutExtension(nfdName),
            moves: [RenameMove(from: source, to: nfdPath)],
          ),
        ],
        tempDir,
        renameFile: countingRename,
        canonicalPath: apfsLike,
      );

      // The rename must never be attempted at all -- once File.rename runs,
      // the other photo is already gone.
      expect(renameCalls, 0);
      expect(outcome.renamedCount, 0);
      expect(outcome.idMap, isEmpty);
      expect(outcome.partialIdMap, isEmpty);
      expect(outcome.failures, hasLength(1));
      // The lead asked for a message the user can act on: both paths and the
      // reason.
      expect(outcome.failures.single.name, contains('A.JPG'));
      expect(outcome.failures.single.reason, contains('different file'));
      expect(outcome.failures.single.reason, contains(nfcPath));
    });

    test('TC-725 a normalization-only rename of a file onto ITSELF is still '
        'performed', () async {
      // The guard must not refuse the legal in-place rename: same file, two
      // spellings. This is the same shape as the case-only rename of TC-720,
      // one layer down.
      final nfcPath = p.join(tempDir.path, nfcName);
      final nfdPath = p.join(tempDir.path, nfdName);

      Future<String?> apfsLike(String path) async {
        final base = p.basename(path);
        if (base == nfcName || base == nfdName) return nfcPath;
        return null;
      }

      final renamed = <String>[];
      Future<void> recordingRename(String f, String t) async {
        renamed.add(t);
      }

      final outcome = await applyRenames(
        [
          RenamePlan(
            oldId: p.basenameWithoutExtension(nfcName),
            newId: p.basenameWithoutExtension(nfdName),
            moves: [RenameMove(from: nfcPath, to: nfdPath)],
          ),
        ],
        tempDir,
        renameFile: recordingRename,
        canonicalPath: apfsLike,
      );

      expect(renamed, [nfdPath]);
      expect(outcome.failures, isEmpty);
      expect(outcome.renamedCount, 1);
    });

    // ---------------------------------------------------------------------
    // SF-1: the guard above (TC-724) was only sampled ONCE, before the retry
    // loop. A transient error triggers up to four retries over ~300ms
    // (delaysMs: 20/40/80/160); an external process racing to create `to`
    // during that window was invisible to the stale pre-loop sample, so the
    // retried rename would silently destroy it -- the exact data-loss shape
    // TC-724 exists to prevent, just reachable through the retry path.
    //
    // The fake distinguishes calls by SEMANTICS (has the external file
    // appeared yet), not by call count, because the guard now runs once
    // before the loop and once per retry attempt -- an exact count would be
    // both fragile and beside the point.
    // ---------------------------------------------------------------------
    test('TC-727 a destination created externally during a transient-error '
        'retry delay is refused on retry, not overwritten', () async {
      final source = p.join(tempDir.path, 'A.JPG');
      final to = p.join(tempDir.path, 'new-A.JPG');
      final otherFile = p.join(tempDir.path, '__external_other__');

      var destinationAppearedExternally = false;

      Future<String?> fakeCanonical(String path) async {
        if (path == to) {
          return destinationAppearedExternally ? otherFile : null;
        }
        if (path == source) return source;
        return null;
      }

      var attempts = 0;
      Future<void> transientThenExternalFile(String f, String t) async {
        attempts++;
        // First attempt: a transient I/O error, and -- simulating another
        // process winning the race during the retry delay -- a different
        // file now sits at `to`.
        destinationAppearedExternally = true;
        throw const FileSystemException(
          'rename failed',
          'A.JPG',
          OSError('Input/output error', 5),
        );
      }

      final outcome = await applyRenames(
        [
          RenamePlan(
            oldId: 'A',
            newId: 'new-A',
            moves: [RenameMove(from: source, to: to)],
          ),
        ],
        tempDir,
        renameFile: transientThenExternalFile,
        canonicalPath: fakeCanonical,
      );

      // The retry must be refused by the re-armed guard before it ever tries
      // to call renameFile a second time -- on the pre-fix logic (guard
      // sampled once, before the loop) this refusal never fires: the stale
      // `destinationBefore == null` sample lets the transient-error retry
      // proceed and overwrite `otherFile`.
      expect(attempts, 1);
      expect(outcome.renamedCount, 0);
      expect(outcome.idMap, isEmpty);
      expect(outcome.partialIdMap, isEmpty);
      expect(outcome.failures, hasLength(1));
      expect(outcome.failures.single.reason, contains('different file'));
      expect(outcome.failures.single.reason, contains(otherFile));
    });

    test('TC-726 the NFC and NFD literals these tests rely on are actually '
        'different strings', () {
      // Guards TC-724/TC-725 from becoming vacuous if an editor or a tool
      // ever normalises this source file.
      expect(nfcName, isNot(nfdName));
      expect(nfcName.runes.toList(), [0x63, 0x61, 0x66, 0xe9, 0x2e, 0x4a, 0x50, 0x47]);
      expect(nfdName.runes.toList(),
          [0x63, 0x61, 0x66, 0x65, 0x301, 0x2e, 0x4a, 0x50, 0x47]);
    });
  });
}
