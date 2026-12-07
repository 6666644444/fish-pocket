"""Run the workbook contracts on an acceptance host, without allowing skips."""
import sys
import unittest

import test_docx_inspection
import test_pptx_inspection
import test_workbook_publication
import test_xlsx_inspection


def main():
    loader = unittest.TestLoader()
    suite = unittest.TestSuite(loader.loadTestsFromModule(module) for module in (
        test_workbook_publication, test_xlsx_inspection, test_docx_inspection, test_pptx_inspection,
    ))
    if loader.errors or suite.countTestCases() == 0:
        raise SystemExit('Workbook contracts could not be discovered.')
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if result.skipped:
        print('Workbook acceptance requires every discovered case to execute.', file=sys.stderr)
    return 0 if result.wasSuccessful() and not result.skipped else 1


if __name__ == '__main__':
    sys.exit(main())
