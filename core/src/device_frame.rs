//! Stable, artwork-independent device-frame choices.
//!
//! Render owns the in-house bezel artwork and metrics for these IDs. Core owns
//! persistence, validation of authored choices, and the source-based suggestion.
use crate::project::Project;
use serde_json::{json, Value};

pub(crate) const IDS: [&str; 4] = [
    "phone-a/black",
    "phone-a/silver",
    "phone-b/black",
    "phone-b/gold",
];

fn phone_like(project: &Project) -> bool {
    let source = &project.session.source;
    matches!(
        source.kind.as_str(),
        "iphone" | "continuity" | "screen_continuity"
    ) || source
        .app_bundle_id
        .as_deref()
        .is_some_and(|id| id.eq_ignore_ascii_case("com.apple.ScreenContinuity"))
        || source
            .window_title
            .as_deref()
            .is_some_and(|title| title.eq_ignore_ascii_case("iPhone Mirroring"))
}

pub(crate) fn query(project: &Project) -> Value {
    let suggested = phone_like(project).then_some(IDS[0]);
    json!({
        "selected_id": project.data.canvas.device_frame,
        "suggested_id": suggested,
        "options": [
            {"id":IDS[0],"model_id":"phone-a","model_name":"Phone A","color_id":"black","color_name":"Black"},
            {"id":IDS[1],"model_id":"phone-a","model_name":"Phone A","color_id":"silver","color_name":"Silver"},
            {"id":IDS[2],"model_id":"phone-b","model_name":"Phone B","color_id":"black","color_name":"Black"},
            {"id":IDS[3],"model_id":"phone-b","model_name":"Phone B","color_id":"gold","color_name":"Gold"}
        ]
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project::{tests::Fixture, Project};
    use serde_json::json;

    #[test]
    fn official_phone_frames_roundtrip_and_mirroring_suggestion_is_source_based() {
        let fixture = Fixture::new();
        let mut project = Project::create(&fixture.0).unwrap();
        project.data.autosave = false;
        let options = query(&project);
        assert_eq!(options["options"].as_array().unwrap().len(), IDS.len());
        assert!(options["suggested_id"].is_null());
        for id in IDS {
            project
                .apply(&json!({"op":"set","path":"canvas.device_frame","value":id}))
                .unwrap();
            assert_eq!(query(&project)["selected_id"], id);
            project.save(&fixture.0).unwrap();
            assert_eq!(
                Project::open(&fixture.0)
                    .unwrap()
                    .data
                    .canvas
                    .device_frame
                    .as_deref(),
                Some(id)
            );
        }
        project.session.source.kind = "window".into();
        project.session.source.app_bundle_id = Some("com.apple.ScreenContinuity".into());
        assert_eq!(query(&project)["suggested_id"], IDS[0]);
        // Detection is a suggestion only and never rewrites the user's choice.
        assert_eq!(query(&project)["selected_id"], IDS[3]);
    }
}
