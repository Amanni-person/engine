// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");

const Frame = @import("Frame.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const Element = @import("webapi/Element.zig");
const Node = @import("webapi/Node.zig");

const Allocator = std.mem.Allocator;

const SelectOption = struct {
    value: []const u8,
    text: []const u8,

    pub fn jsonStringify(self: *const SelectOption, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("value");
        try jw.write(self.value);
        try jw.objectField("text");
        try jw.write(self.text);
        try jw.endObject();
    }
};

const FormField = struct {
    backendNodeId: ?u32 = null,
    node: *Node,
    tag_name: []const u8,
    name: ?[]const u8,
    input_type: ?[]const u8,
    required: bool,
    disabled: bool,
    value: ?[]const u8,
    placeholder: ?[]const u8,
    options: []SelectOption,
    validation_message: []const u8 = "",

    pub fn jsonStringify(self: *const FormField, jw: anytype) !void {
        try jw.beginObject();

        if (self.backendNodeId) |id| {
            try jw.objectField("backendNodeId");
            try jw.write(id);
        }

        try jw.objectField("tagName");
        try jw.write(self.tag_name);

        if (self.name) |v| {
            try jw.objectField("name");
            try jw.write(v);
        }

        if (self.input_type) |v| {
            try jw.objectField("inputType");
            try jw.write(v);
        }

        try jw.objectField("required");
        try jw.write(self.required);

        try jw.objectField("disabled");
        try jw.write(self.disabled);

        if (self.value) |v| {
            try jw.objectField("value");
            try jw.write(v);
        }

        if (self.validation_message.len != 0) {
            try jw.objectField("validationMessage");
            try jw.write(self.validation_message);
        }

        if (self.placeholder) |v| {
            try jw.objectField("placeholder");
            try jw.write(v);
        }

        if (self.options.len > 0) {
            try jw.objectField("options");
            try jw.beginArray();
            for (self.options) |opt| {
                try opt.jsonStringify(jw);
            }
            try jw.endArray();
        }

        try jw.endObject();
    }
};

const FormInfo = struct {
    backendNodeId: ?u32 = null,
    node: *Node,
    action: ?[]const u8,
    method: ?[]const u8,
    fields: []FormField,

    pub fn writeHeader(self: *const FormInfo, jw: anytype) !void {
        try jw.beginObject();

        if (self.backendNodeId) |id| {
            try jw.objectField("backendNodeId");
            try jw.write(id);
        }

        if (self.action) |v| {
            try jw.objectField("action");
            try jw.write(v);
        }

        if (self.method) |v| {
            try jw.objectField("method");
            try jw.write(v);
        }

        try jw.objectField("fields");
        try jw.beginArray();
    }

    pub fn jsonStringify(self: *const FormInfo, jw: anytype) !void {
        try self.writeHeader(jw);
        for (self.fields) |field| {
            try field.jsonStringify(jw);
        }
        try jw.endArray();
        try jw.endObject();
    }
};

pub const BoundedJson = struct {
    text: []const u8,
    truncated: bool,
    emitted_forms: usize,
    total_forms: usize,
    emitted_fields: usize,
    total_fields: usize,
};

/// Register nodes and serialize `forms_data` as a JSON array bounded by
/// `max_bytes` (always valid JSON when `max_bytes >= 2`). Breaks on the first
/// form or field that would exceed the budget. When `max_bytes < 2`, returns
/// `"[]"` without registering nodes (`truncated` is true if any form exists).
pub fn renderJsonBounded(
    arena: Allocator,
    forms_data: []FormInfo,
    registry: anytype,
    max_bytes: usize,
) !BoundedJson {
    var total_fields: usize = 0;
    for (forms_data) |form| total_fields += form.fields.len;

    if (max_bytes < 2) {
        return .{
            .text = "[]",
            .truncated = forms_data.len > 0,
            .emitted_forms = 0,
            .total_forms = forms_data.len,
            .emitted_fields = 0,
            .total_fields = total_fields,
        };
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte('[');
    var emitted_forms: usize = 0;
    var emitted_fields: usize = 0;
    var truncated = false;

    // Reserve 3 bytes for closing `]}` of the active form and `]` of the array.
    const reserve = 3;

    outer: for (forms_data) |*form| {
        const form_start = out.written().len;
        const form_reg = try registry.register(form.node);
        form.backendNodeId = form_reg.id;

        if (emitted_forms > 0) try out.writer.writeByte(',');
        var form_jw: std.json.Stringify = .{ .writer = &out.writer };
        try form.writeHeader(&form_jw);

        if (form.fields.len == 0) {
            if (out.written().len + reserve > max_bytes) {
                out.shrinkRetainingCapacity(form_start);
                truncated = true;
                break :outer;
            }
            try out.writer.writeAll("]}");
            emitted_forms += 1;
            continue;
        }

        var form_fields: usize = 0;
        for (form.fields) |*field| {
            const field_start = out.written().len;
            const field_reg = try registry.register(field.node);
            field.backendNodeId = field_reg.id;

            if (form_fields > 0) try out.writer.writeByte(',');
            var field_jw: std.json.Stringify = .{ .writer = &out.writer };
            try field.jsonStringify(&field_jw);

            if (out.written().len + reserve > max_bytes) {
                truncated = true;
                if (form_fields == 0) {
                    out.shrinkRetainingCapacity(form_start);
                } else {
                    out.shrinkRetainingCapacity(field_start);
                    try out.writer.writeAll("]}");
                }
                break :outer;
            }
            if (form_fields == 0) emitted_forms += 1;
            form_fields += 1;
            emitted_fields += 1;
        }
        try out.writer.writeAll("]}");
    }
    try out.writer.writeByte(']');

    return .{
        .text = out.written(),
        .truncated = truncated,
        .emitted_forms = emitted_forms,
        .total_forms = forms_data.len,
        .emitted_fields = emitted_fields,
        .total_fields = total_fields,
    };
}

/// Populate backendNodeId on each form and its fields by registering
/// their nodes in the given registry. Works with both CDP and MCP registries.
pub fn registerNodes(forms_data: []FormInfo, registry: anytype) !void {
    for (forms_data) |*form| {
        const form_registered = try registry.register(form.node);
        form.backendNodeId = form_registered.id;
        for (form.fields) |*field| {
            const field_registered = try registry.register(field.node);
            field.backendNodeId = field_registered.id;
        }
    }
}

/// Collect all forms and their fields under `root`.
/// Uses Form.getElements() to include fields outside the <form> that
/// reference it via the form="id" attribute, matching browser behavior.
/// `arena` must be an arena allocator — returned slices borrow its memory.
pub fn collectForms(
    arena: Allocator,
    root: *Node,
    frame: *Frame,
    include_validation: bool,
) ![]FormInfo {
    var forms: std.ArrayList(FormInfo) = .empty;

    var tw = TreeWalker.Full.ElementsOf(Element.Html.Form).init(root, .{});
    while (tw.next()) |form| {
        const el = form.asElement();

        const fields = try collectFormFields(arena, form, frame, include_validation);
        if (fields.len == 0) continue;

        const action_attr = el.getAttributeInterned("action");
        const method_str = form.getMethod();

        try forms.append(arena, .{
            .node = el.asNode(),
            .action = if (action_attr) |a| if (a.len > 0) a else null else null,
            .method = method_str,
            .fields = fields,
        });
    }

    return forms.items;
}

fn collectFormFields(
    arena: Allocator,
    form: *Element.Html.Form,
    frame: *Frame,
    include_validation: bool,
) ![]FormField {
    var fields: std.ArrayList(FormField) = .empty;
    var form_aria_disabled: ?bool = null;

    var elements = try form.getElements(frame);
    var it = elements.iterator();
    while (it.next()) |el| {
        const node = el.asNode();

        if (el.is(Element.Html.Input)) |input| {
            switch (input._input_type) {
                .hidden, .submit, .reset, .button, .image => continue,
                else => {},
            }

            try fields.append(arena, .{
                .node = node,
                .tag_name = "input",
                .name = el.getName(),
                .input_type = input._input_type.toString(),
                .required = el.getAttributeInterned("required") != null,
                .disabled = fieldDisabled(el, form.asNode(), frame, &form_aria_disabled),
                .value = input.getRedactedValue(),
                .validation_message = if (include_validation) input.getRedactedValidationMessage(frame) else "",
                .placeholder = el.getAttributeInterned("placeholder"),
                .options = &.{},
            });
            continue;
        }

        if (el.is(Element.Html.TextArea)) |textarea| {
            try fields.append(arena, .{
                .node = node,
                .tag_name = "textarea",
                .name = el.getName(),
                .input_type = null,
                .required = el.getAttributeInterned("required") != null,
                .disabled = fieldDisabled(el, form.asNode(), frame, &form_aria_disabled),
                .value = try textarea.getValue(arena),
                .validation_message = if (include_validation) textarea.getValidationMessage() else "",
                .placeholder = el.getAttributeInterned("placeholder"),
                .options = &.{},
            });
            continue;
        }

        if (el.is(Element.Html.Select)) |select| {
            const options = try collectSelectOptions(arena, node, frame);

            try fields.append(arena, .{
                .node = node,
                .tag_name = "select",
                .name = el.getName(),
                .input_type = null,
                .required = el.getAttributeInterned("required") != null,
                .disabled = fieldDisabled(el, form.asNode(), frame, &form_aria_disabled),
                .value = select.getValue(frame),
                .validation_message = if (include_validation) select.getValidationMessage() else "",
                .placeholder = null,
                .options = options,
            });
            continue;
        }

        // Button elements from getElements() - skip (not fillable)
    }

    return fields.items;
}

/// Native disabled or effective `aria-disabled`, caching the form's own
/// ancestor resolution so fields inside `<form>` don't repeatedly climb above it.
fn fieldDisabled(el: *Element, form_node: *Node, frame: *const Frame, form_aria_disabled: *?bool) bool {
    if (el.isDisabled()) return true;
    var current: ?*Node = el.asNode();
    while (current) |node| : (current = node.flatTreeParent(frame)) {
        if (node == form_node) {
            if (form_aria_disabled.* == null) {
                form_aria_disabled.* = form_node.isAriaDisabled(frame);
            }
            return form_aria_disabled.*.?;
        }
        if (node.is(Element)) |anc| {
            if (anc.ariaDisabledState()) |state| return state;
        }
    }
    return false;
}

fn collectSelectOptions(
    arena: Allocator,
    select_node: *Node,
    frame: *Frame,
) ![]SelectOption {
    var options: std.ArrayList(SelectOption) = .empty;
    var tw = TreeWalker.Full.ElementsOf(Element.Html.Option).init(select_node, .{});
    while (tw.next()) |option| {
        try options.append(arena, .{
            .value = option.getValue(frame),
            .text = option.getText(frame),
        });
    }

    return options.items;
}
