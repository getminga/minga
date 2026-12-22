//! The whole suite a state crate runs, run on the reference itself: the seven bug-configuration tests, the generated comparison (criterion 6, first half) and the corpus replay (criterion 8).

minga_reference::frame_model_tests!(minga_reference::Reference);
