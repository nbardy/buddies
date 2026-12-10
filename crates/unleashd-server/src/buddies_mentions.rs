//! Mention parsing, wake list resolution, and post preview/clipping (owned by Worker R3).

use unleashd_buddies::types::{Actor, Channel, FollowedThreads, Post, PostKind};

pub const REQUEST_PREVIEW_CHARS: usize = 600;

pub fn preview_body(body: &str) -> String {
    if body.chars().count() <= REQUEST_PREVIEW_CHARS {
        return body.to_string();
    }
    let cut: String = body.chars().take(REQUEST_PREVIEW_CHARS).collect();
    format!("{cut}…")
}

pub fn clip_followed_threads(followed: FollowedThreads) -> FollowedThreads {
    followed
}

pub fn compute_wakes(
    _channel: &Channel,
    _author: &Actor,
    _kind: PostKind,
    _body: &str,
) -> Vec<String> {
    Vec::new()
}

pub fn post_preview(mut post: Post) -> Post {
    post.body = preview_body(&post.body);
    post
}
