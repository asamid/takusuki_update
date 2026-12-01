# Takusuki Update Bundle

このdirectoryは、`takusuki_update5.sh`が利用するTakusuki固有のruntime bundle sourceを
管理します。

canonical source:

```text
bundle/takusuki-update3-bundle/
```

```text
bundle/
├── README.md
└── takusuki-update3-bundle/
    ├── assets/
    │   ├── unknown.png
    │   └── unknown.png.sha256
    ├── bundle-manifest.tsv
    └── misskey-patches/
        ├── 001-max-note-text-length.patch
        ├── 010-exp003-federation-chart-blocked-host.patch
        ├── 020-gallery-file-limit-256.patch
        ├── 030-note-blocked-host-query-optimization.patch
        ├── 040-avatar-decoration-category-sort.patch
        ├── 040-upstream-snapshots.txt
        ├── 050-object-storage-consistency.patch
        ├── patch-manifest.tsv
        └── series
```

## Managed patches

- `001-max-note-text-length.patch`: `MAX_NOTE_TEXT_LENGTH`を5000へ変更
- `010-exp003-federation-chart-blocked-host.patch`: FederationChart
  blocked-host matchingの性能を改善
- `020-gallery-file-limit-256.patch`: Gallery create/update APIの`fileIds`上限を
  32から256へ拡張
- `030-note-blocked-host-query-optimization.patch`: Note検索/TLでblocked hostを
  DNS suffix等値照合し、巨大なspread parameter SQLを回避

- `040-avatar-decoration-category-sort.patch` はアバターデコレーションのカテゴリ表示順を整えます。
- `050-object-storage-consistency.patch` はDriveのS3書き込み後にオブジェクトとDB登録を照合します。

020は次の双方を変更します。

- `packages/backend/src/server/api/endpoints/gallery/posts/create.ts`
- `packages/backend/src/server/api/endpoints/gallery/posts/update.ts`

DB schema変更とmigrationはありません。2026-09-03にMisskey 2026.7.0のProductionへ
same-version deploymentとして適用済みです。

## Release identity

Release IDとMisskey versionは分離しています。5.1.3 format 2 bundleは対象を拒否する固定値ではなく、
深い互換性証拠が存在する参照version/commitを記録します。

```text
release_id: 5.1.3
compatibility_reference_version: 2026.11.1
compatibility_reference_commit: f14aeee1bdb6a97e8f5d1ff3ecfb570cc5ad608c
bundle_sha256: 8dbdcd8e20823dcdcc149405162ebb78245abb26656ebac7c6c34a605537bded
```
異なる公式tagにもpatch適用を試せますが、参照version外は未検証targetとして記録されます。

## Build and validation

```bash
./scripts/build-bundle.sh
./scripts/verify-release.sh
```

canonical sourceを手動でZIP化しないでください。`bundle-manifest.tsv`を無視してfileを
追加したり、generated ZIPを直接編集したりすると、inventoryまたはdeterministic SHAが
変わります。source変更時はmanifestのhash/size/inventoryを更新し、buildとrelease検証を
必ず実行してください。
