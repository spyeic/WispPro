from wisp_server.prompt import PromptParts, build_prompt


def test_prompt_requires_one_equation_per_math_block():
    prompt = build_prompt(PromptParts(current_text="Solve it.", current_image_numbers=[]))

    assert "One equation per math block: a single relation or equality chain on its own line." in prompt


def test_prompt_asks_for_two_level_subpart_labels():
    prompt = build_prompt(PromptParts(current_text="Solve it.", current_image_numbers=[]))

    assert 'For a subpart, write the main number, then the printed sub label in parentheses: "1(a)"' in prompt
