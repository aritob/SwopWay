import unittest

from gateway.claude.toolgap import fix_messages


class ToolGapTests(unittest.TestCase):
    def test_anthropic_dangling_call_gets_synthetic_result(self):
        messages = [
            {
                "role": "assistant",
                "content": [{"type": "tool_use", "id": "t1", "name": "read", "input": {}}],
            }
        ]
        fixed, changed = fix_messages(messages)
        self.assertTrue(changed)
        self.assertEqual([message["role"] for message in fixed], ["assistant", "user"])
        self.assertEqual(fixed[1]["content"][0]["tool_use_id"], "t1")

    def test_anthropic_orphan_result_gets_synthetic_call(self):
        messages = [
            {
                "role": "user",
                "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}],
            }
        ]
        fixed, changed = fix_messages(messages)
        self.assertTrue(changed)
        self.assertEqual([message["role"] for message in fixed], ["assistant", "user"])
        self.assertEqual(fixed[0]["content"][1]["id"], "t1")

    def test_anthropic_paired_history_is_not_modified(self):
        messages = [
            {
                "role": "assistant",
                "content": [
                    {"type": "thinking", "thinking": "x", "signature": "sig"},
                    {"type": "tool_use", "id": "t1", "name": "read", "input": {}},
                ],
            },
            {
                "role": "user",
                "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}],
            },
        ]
        fixed, changed = fix_messages(messages)
        self.assertFalse(changed)
        self.assertEqual(fixed, messages)

    def test_openai_orphan_tool_result_gets_synthetic_call(self):
        messages = [{"role": "tool", "tool_call_id": "c1", "content": "ok"}]
        fixed, changed = fix_messages(messages)
        self.assertTrue(changed)
        self.assertEqual([message["role"] for message in fixed], ["assistant", "tool"])
        self.assertEqual(fixed[0]["tool_calls"][0]["id"], "c1")

    def test_openai_dangling_call_gets_synthetic_result(self):
        messages = [
            {
                "role": "assistant",
                "tool_calls": [
                    {
                        "id": "c1",
                        "type": "function",
                        "function": {"name": "read", "arguments": "{}"},
                    }
                ],
            }
        ]
        fixed, changed = fix_messages(messages)
        self.assertTrue(changed)
        self.assertEqual([message["role"] for message in fixed], ["assistant", "tool"])
        self.assertEqual(fixed[1]["tool_call_id"], "c1")


if __name__ == "__main__":
    unittest.main()

