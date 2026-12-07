package protocol

import (
	"encoding/binary"
	"unicode/utf8"
)

// decodeQuestionCard accepts only a complete and internally consistent offer.
func decodeQuestionCard(section []byte) *QuestionCard {
	if len(section) < 11 || section[8] > 1 {
		return nil
	}
	card := &QuestionCard{Offer: binary.BigEndian.Uint64(section), Focused: section[8] == 1, Step: int(section[9])}
	count := int(section[10])
	if card.Offer == 0 || count < 1 || count > 4 || card.Step > count || (count == 1 && card.Step == count) {
		return nil
	}
	offset := 11
	readText := func(limit int) (string, bool) {
		text, end, ok := readString16(section, offset)
		offset = end
		return text, ok && len(text) <= limit && utf8.ValidString(text)
	}
	card.Steps = make([]QuestionStep, count)
	for i := range card.Steps {
		header, ok := readText(64)
		if !ok || offset >= len(section) || section[offset] > 1 {
			return nil
		}
		card.Steps[i] = QuestionStep{Header: header, Answered: section[offset] == 1}
		offset++
	}
	var ok bool
	card.Prompt, ok = readText(4096)
	if !ok || len(section)-offset < 2 || section[offset] > 1 {
		return nil
	}
	card.MultiSelect = section[offset] == 1
	count = int(section[offset+1])
	offset += 2
	if count > 8 {
		return nil
	}
	card.Options = make([]QuestionOption, count)
	for i := range card.Options {
		label, ok := readText(256)
		if !ok || label == "" {
			return nil
		}
		description, ok := readText(4096)
		if !ok || len(section)-offset < 2 || section[offset] > 1 || section[offset+1] > 1 {
			return nil
		}
		card.Options[i] = QuestionOption{Label: label, Description: description, Recommended: section[offset] == 1, Checked: section[offset+1] == 1}
		offset += 2
	}
	if offset >= len(section) || int(section[offset]) > count {
		return nil
	}
	card.Highlight = int(section[offset])
	offset++
	card.Typed, ok = readText(4096)
	if !ok || len(section)-offset < 3 || section[offset] > 1 {
		return nil
	}
	card.Editing = section[offset] == 1
	card.Cursor = int(binary.BigEndian.Uint16(section[offset+1:]))
	offset += 3
	card.SubmitLabel, ok = readText(128)
	if !ok {
		return nil
	}
	card.QueueNote, ok = readText(128)
	if !ok || offset != len(section) || (card.Editing && (!card.Focused || card.Highlight != count)) || card.Cursor > utf8.RuneCountInString(card.Typed) {
		return nil
	}
	return card
}
