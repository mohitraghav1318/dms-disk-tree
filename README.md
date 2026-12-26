# Disk Tree

A desktop widget for [Dux Shell (DMS)](https://github.com/duxlabs-dev/dux-shell) that shows what fills your disk, which folders are growing, and what you can delete, remove or move to another drive.

> **Early version (0.1.0).** The scanner is tested, but the widget has had little use on real desktops so far. Please open an issue if something looks wrong.

**It only reads file sizes. It never deletes, moves or changes your files.** Its buttons open a folder or copy a command, and you decide what to run.

## What it shows

- **Summary:** how the used space is divided, and when the disk will be full at the current pace.
- **Suggestions:** caches and leftovers to delete, apps you may not need, and folders that could live on an external drive.
- **Folders:** the full tree, largest first, with the growth of each folder.
- **Keep an eye on:** the folder that is growing fastest.

## Install

Needs DMS 2.2 or newer and Python 3.

```sh
git clone https://github.com/mohitraghav1318/dms-disk-tree ~/.config/dms/plugins/diskTree
```

Then open DMS Settings → Plugins, scan for plugins, enable **Disk Tree**, and add it as a desktop widget.

## Good to know

- Growth needs history. The first comparison appears the day after the first scan, and the "disk full" estimate after three days.
- It covers the partitions that hold `/` and your home folder. Other partitions and external drives are skipped.
- It runs without admin rights. Space it can't look into is shown as "Locked files" under Other system files.
- 1 GB here means 1024 MB, the same as `du -h`.
- Sizes and folder names are stored only on your computer, in `~/.local/state/dms-disk-tree/`.

## How suggestions are chosen

Fixed rules, no guessing about file contents:

| Type | Rule |
|---|---|
| Delete | Known caches, the Trash, old system logs, and `node_modules`, `.next`, `venv` or `target` in projects not edited for 30 days |
| Remove app | Older snap versions, a second browser, and some known large apps not used for 60 days |
| Move | Pictures, Videos, Music, Downloads, and large folders with no changes for 90 days. Code projects are never suggested. |

Leave anything out with **Never suggest** in the settings.

## Development

```sh
python3 -m unittest discover tests
python3 disktree.py scan
```

## License

MIT
