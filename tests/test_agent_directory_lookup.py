#!/usr/bin/env python3
"""Agent directory-lookup contract tests — node-side read-only LDAP search.

Run: python3 tests/test_agent_directory_lookup.py

Invariants under test:
  * username / uri / base are grammar-pinned before reaching argv;
  * the attribute set is clamped to a fixed allowlist, never caller-wide;
  * a missing ldapsearch binary reports provider_unavailable honestly;
  * LDIF output parses into a normalized directory record.
"""

import os
import sys
import unittest
from unittest import mock

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent.collectors import user_lookup as ul  # noqa: E402

URI = "ldaps://ldap.case.edu"
BASE = "ou=People,o=cwru.edu,o=isp"

LDIF = """dn: uid=zzz9,ou=People,o=cwru.edu,o=isp
uid: zzz9
displayName: Test Person
mail: zzz9@case.edu
title: Graduate Student
ou: EECS

"""


class DirectoryLookupTests(unittest.TestCase):

    def test_invalid_username_rejected(self):
        for bad in ("zzz9;DROP", "a b", "$(x)", "", None):
            r = ul.collect_directory_lookup({}, bad, URI, BASE)
            self.assertEqual(r["status"], "invalid_request", bad)

    def test_uri_and_base_grammar(self):
        r = ul.collect_directory_lookup({}, "zzz9", "http://evil", BASE)
        self.assertEqual(r["status"], "invalid_request")
        r = ul.collect_directory_lookup({}, "zzz9", URI, "not a dn!")
        self.assertEqual(r["status"], "invalid_request")
        r = ul.collect_directory_lookup(
            {}, "zzz9", "ldaps://h:$(id)", BASE)
        self.assertEqual(r["status"], "invalid_request")

    def test_attrs_clamped_to_allowlist(self):
        with mock.patch.object(ul.shutil, "which",
                               return_value="/usr/bin/ldapsearch"), \
             mock.patch.object(ul, "run",
                               return_value=(0, LDIF, "")) as runmock:
            r = ul.collect_directory_lookup(
                {}, "zzz9", URI, BASE, "mail,evilAttr,userPassword")
            self.assertEqual(r["status"], "ok")
            argv = runmock.call_args[0][0]
            self.assertIn("mail", argv)
            self.assertNotIn("evilAttr", argv)
            self.assertNotIn("userPassword", argv)
            # Anonymous bind only — no -D / -y / -w ever reaches argv.
            for flag in ("-D", "-y", "-w", "-W"):
                self.assertNotIn(flag, argv)
            # Username travels as a single filter argv element.
            self.assertIn("(uid=zzz9)", argv)

    def test_missing_binary_is_honest_unavailable(self):
        with mock.patch.object(ul.shutil, "which", return_value=None):
            r = ul.collect_directory_lookup({}, "zzz9", URI, BASE)
            self.assertTrue(r["ok"])
            self.assertEqual(r["status"], "provider_unavailable")
            self.assertIsNone(r["user"])

    def test_ldif_parse_and_record_shape(self):
        with mock.patch.object(ul.shutil, "which",
                               return_value="/usr/bin/ldapsearch"), \
             mock.patch.object(ul, "run",
                               return_value=(0, LDIF, "")):
            r = ul.collect_directory_lookup({}, "zzz9", URI, BASE)
        self.assertEqual(r["status"], "ok")
        u = r["user"]
        self.assertEqual(u["username"], "zzz9")
        self.assertEqual(u["display_name"], "Test Person")
        self.assertEqual(u["email"], "zzz9@case.edu")
        self.assertEqual(u["title"], "Graduate Student")
        self.assertEqual(u["department"], "EECS")
        self.assertEqual(u["ldap_dn"],
                         "uid=zzz9,ou=People,o=cwru.edu,o=isp")
        self.assertEqual(r["source"], "node_ldap")

    def test_empty_result_is_not_found(self):
        with mock.patch.object(ul.shutil, "which",
                               return_value="/usr/bin/ldapsearch"), \
             mock.patch.object(ul, "run", return_value=(0, "", "")):
            r = ul.collect_directory_lookup({}, "nobody9", URI, BASE)
            self.assertEqual(r["status"], "not_found")

    def test_unreachable_directory_is_honest(self):
        with mock.patch.object(ul.shutil, "which",
                               return_value="/usr/bin/ldapsearch"), \
             mock.patch.object(ul, "run",
                               return_value=(1, "", "Can't contact "
                                             "LDAP server")):
            r = ul.collect_directory_lookup({}, "zzz9", URI, BASE)
            self.assertEqual(r["status"], "directory_unreachable")

    def test_base64_attribute_decoded(self):
        ldif = ("dn: uid=a,o=x\n"
                "uid: a\n"
                "displayName:: VGVzdCBQZXJzb24=\n")
        parsed = ul._parse_ldif(ldif)
        self.assertEqual(parsed["displayName"], ["Test Person"])


if __name__ == "__main__":
    unittest.main()
