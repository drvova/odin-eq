package dsp

import "core:testing"

@(test)
autoeq_index_with_awkward_names :: proc(t: ^testing.T) {
	list := autoeq_index_parse(`# Index
This is a list of all equalization profiles.

- [Sennheiser HD 600 (2020)](./crinacle/GRAS%2043AG-7%20over-ear/Sennheiser%20HD%20600%20(2020)) by crinacle on GRAS 43AG-7
- [Bose Headset` + "\u200b" + `](./Rtings/HMS%20II.3%20over-ear/Bose%20Headset%E2%80%8B) by Rtings on HMS II.3
- [Broken](./no end
- [Side by Side](./Filk/over-ear/Side%20by%20Side) by Filk`)
	defer delete(list)
	testing.expect_value(t, len(list), 3)
	testing.expect_value(t, list[0], Headphone{"Sennheiser HD 600 (2020)", "crinacle on GRAS 43AG-7", "crinacle/GRAS%2043AG-7%20over-ear/Sennheiser%20HD%20600%20(2020)"})
	testing.expect_value(t, list[1].name, "Bose Headset")
	testing.expect_value(t, list[1].path, "Rtings/HMS%20II.3%20over-ear/Bose%20Headset%E2%80%8B") // the real folder keeps it
	testing.expect_value(t, list[2].source, "Filk")
	testing.expect_value(t, search_key("BÖHM B-66 (ANC)", context.temp_allocator), "böhm b 66 anc")
	testing.expect_value(t, search_match("sennheiser hd 600", "hd600"), Match.Start)
	testing.expect_value(t, search_match("denon ah d600", "hd600"), Match.Inside)
	testing.expect_value(t, search_match("denon ah d600", "ah d600"), Match.Start)
	testing.expect_value(t, search_match("sennheiser hd 60", "hd600"), Match.None)
}

@(test)
autoeq_target_column :: proc(t: ^testing.T) {
	rows, ok := autoeq_target("frequency,raw,target\n20.00,-7.88,3.43\n\n1000.00,0.10,0.00\n", context.temp_allocator)
	testing.expect(t, ok && rows == "20.00,3.43\n1000.00,0.00\n", rows)
	_, ok = autoeq_target("frequency,raw\n20,1\n", context.temp_allocator)
	testing.expect(t, !ok)
}
