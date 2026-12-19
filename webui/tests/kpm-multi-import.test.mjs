import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import {
    MAX_SUPPORTED_KPM_ABI,
    EXTRA_ITEM_MAX_NUM,
    validateKpmMetadata,
    processKpmBatch,
    buildEmbedPatchArgs,
    formatBatchItemLine,
} from '../page/kpm-batch.js';

// 1. Metadata & ABI/version validation checks
{
    const legacy = validateKpmMetadata({ name: 'demo-legacy', version: '1.0.0' }, { mode: 'load' });
    assert.equal(legacy.ok, true);
    assert.equal(legacy.abi.label, 'legacy');
    assert.equal(legacy.abi.numeric, 0);

    const abi1 = validateKpmMetadata({ name: 'demo-abi1', version: '1.2.3', abi: '1' }, { mode: 'embed' });
    assert.equal(abi1.ok, true);
    assert.equal(abi1.abi.label, 'ABI 1');
    assert.equal(abi1.abi.numeric, 1);

    const futureAbi = validateKpmMetadata(
        { name: 'demo-future', version: '2.0.0', abi: String(MAX_SUPPORTED_KPM_ABI + 1) },
        { mode: 'load' }
    );
    assert.equal(futureAbi.ok, false);
    assert.equal(futureAbi.reason, 'unsupported_abi');

    const badAbi = validateKpmMetadata({ name: 'demo-bad-abi', version: '1.0.0', abi: 'v1-beta' }, { mode: 'embed' });
    assert.equal(badAbi.ok, false);
    assert.equal(badAbi.reason, 'invalid_abi');

    const missingVer = validateKpmMetadata({ name: 'demo-nover', version: '(null)', abi: '1' }, { mode: 'load' });
    assert.equal(missingVer.ok, false);
    assert.equal(missingVer.reason, 'invalid_version');

    const badName = validateKpmMetadata({ name: '../evil', version: '1.0.0' }, { mode: 'install' });
    assert.equal(badName.ok, false);
    assert.equal(badName.reason, 'invalid_name');

    const longEmbedName = validateKpmMetadata(
        { name: 'a'.repeat(32), version: '1.0.0', abi: '1' },
        { mode: 'embed' }
    );
    assert.equal(longEmbedName.ok, false);
    assert.equal(longEmbedName.reason, 'name_too_long');

    const dup = validateKpmMetadata(
        { name: 'dup-mod', version: '1.0.0', abi: '1' },
        { mode: 'embed', existingNames: new Set(['dup-mod']) }
    );
    assert.equal(dup.ok, false);
    assert.equal(dup.reason, 'duplicate_name');

    const limitHit = validateKpmMetadata(
        { name: 'over-limit', version: '1.0.0', abi: '1' },
        { mode: 'embed', currentEmbeddedCount: EXTRA_ITEM_MAX_NUM }
    );
    assert.equal(limitHit.ok, false);
    assert.equal(limitHit.reason, 'embed_limit_exceeded');

    const nullInfo = validateKpmMetadata(null, { mode: 'load' });
    assert.equal(nullInfo.ok, false);
    assert.equal(nullInfo.reason, 'invalid_kpm');
}

// 2. Batch processing: continues on per-file failure and reports every file individually
{
    const files = [
        { name: 'ok1.kpm' },
        { name: 'not_a_kpm.zip' },
        { name: 'bad_abi.kpm' },
        { name: 'throw_err.kpm' },
        { name: 'ok2.kpm' },
    ];
    const visited = [];
    const batch = await processKpmBatch(files, {
        accept: '.kpm',
        async processFile(file) {
            visited.push(file.name);
            if (file.name === 'bad_abi.kpm') {
                return { ok: false, name: 'future', reason: 'unsupported_abi', message: 'Incompatible KPM ABI 2' };
            }
            if (file.name === 'throw_err.kpm') {
                throw new Error('simulated io failure');
            }
            return { ok: true, name: file.name.replace('.kpm', '') };
        },
    });

    assert.equal(batch.aborted, false);
    assert.deepEqual(visited, ['ok1.kpm', 'bad_abi.kpm', 'throw_err.kpm', 'ok2.kpm']);
    assert.equal(batch.results.length, 5);
    assert.equal(batch.succeeded.length, 2);
    assert.equal(batch.failed.length, 3);
    assert.equal(batch.failed[0].reason, 'invalid_extension');
    assert.equal(batch.failed[1].reason, 'unsupported_abi');
    assert.equal(batch.failed[2].reason, 'error');
    assert.match(formatBatchItemLine(batch.succeeded[0]), /^✓ ok1/);
    assert.match(formatBatchItemLine(batch.failed[1]), /^✗ future \(bad_abi\.kpm\): Incompatible KPM ABI 2$/);
}

// 3. Batch processing: AbortController stops remaining files cleanly
{
    const controller = new AbortController();
    const files = [{ name: 'a.kpm' }, { name: 'b.kpm' }, { name: 'c.kpm' }];
    const batch = await processKpmBatch(files, {
        accept: '.kpm',
        signal: controller.signal,
        async processFile(file, idx) {
            if (idx === 1) {
                controller.abort();
                throw new DOMException('Aborted', 'AbortError');
            }
            return { ok: true, name: file.name };
        },
    });
    assert.equal(batch.aborted, true);
    assert.equal(batch.succeeded.length, 1);
}

// 4. Multiple embedded KPMs passed together in one boot_patch.sh -> kptools invocation
{
    const args = buildEmbedPatchArgs(
        '/dev/block/by-name/boot_a',
        true,
        '/data/adb/modules/KPatch-Next',
        [
            { name: 'kpmA', fileName: 'embed_1.kpm', args: 'foo=1', event: 'pre-kernel-init' },
            { name: 'kpmB', fileName: 'embed_2.kpm', args: '', event: 'post-kernel-init' },
        ],
        [
            { name: 'existingC', args: 'bar=2', event: 'paging-init' },
        ]
    );

    assert.deepEqual(args, [
        'sh',
        '/data/adb/modules/KPatch-Next/patch/boot_patch.sh',
        '/dev/block/by-name/boot_a',
        'true',
        '-M', '/data/adb/modules/KPatch-Next/tmp/embed_1.kpm',
        '-A', 'foo=1',
        '-V', 'pre-kernel-init',
        '-T', 'kpm',
        '-M', '/data/adb/modules/KPatch-Next/tmp/embed_2.kpm',
        '-V', 'post-kernel-init',
        '-T', 'kpm',
        '-E', 'existingC',
        '-A', 'bar=2',
        '-V', 'paging-init',
        '-T', 'kpm',
    ]);
}

// 5. Source wiring invariants for multi-select file picker in WebUI
{
    const kpmSrc = readFileSync(new URL('../page/kpm.js', import.meta.url), 'utf8');
    const patchSrc = readFileSync(new URL('../page/patch.js', import.meta.url), 'utf8');
    const html = readFileSync(new URL('../index.html', import.meta.url), 'utf8');

    assert.ok(kpmSrc.includes('input.multiple = multiple;'), 'kpm.js must toggle input.multiple');
    assert.equal((kpmSrc.match(/\{\s*multiple:\s*true\s*\}/g) || []).length >= 2, true,
        'kpm.js must enable multiple selection in both load and install flows');
    assert.ok(patchSrc.includes('{ multiple: true }'), 'patch.js must enable multiple selection in embedKPM');
    assert.ok(patchSrc.includes('buildEmbedPatchArgs('), 'patch.js must use buildEmbedPatchArgs');
    assert.ok(html.includes('id="kpm-batch-report-dialog"'), 'index.html must include batch report dialog');
}

console.log('KPM multi-select import, ABI/version validation, fault isolation & multi-embed args: PASS');
