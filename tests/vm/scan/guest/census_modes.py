#!/usr/bin/env python3
"""census.py, with the mode and link count of each inode in its rows, which
tell the linked regular files, and with the rows of the inodes that have no
dentry, as `unaliased_inodes`.

census_modes.py CENSUS ARGUMENT..."""

import runpy
import sys

census, *arguments = sys.argv[1:]
module = runpy.run_path(census)
cls, value = module["Census"], module["value"]
read = cls.read_inode


def read_inode(self, inode, *rest, **options):
    row, xarray = read(self, inode, *rest, **options)
    row["mode"] = value(inode.i_mode)
    row["links"] = value(inode.i_nlink)
    if not value(inode.i_dentry.first):
        unaliased.append(row)
    return row, xarray


def run_census(self, *arguments):
    report = run(self, *arguments)
    report["unaliased_inodes"] = unaliased
    return report


unaliased, run = [], cls.run
cls.read_inode, cls.run = read_inode, run_census
sys.argv = [census, *arguments]
module["main"]()
