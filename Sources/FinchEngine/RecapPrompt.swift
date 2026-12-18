import Foundation

extension NoteTemplate {
    /// The style changes what to look for. Evidence, attribution and the
    /// editable recap format are shared by every model and every style.
    public var focus: String {
        if Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true { return chineseFocus }
        return englishFocus
    }

    private var chineseFocus: String {
        switch self {
        case .automatic:
            "根据对话的实际目的安排概览。工作讨论先写结果和承诺，探索性讨论说明新发现和仍不确定的地方。分清各议题的最终状态，别漏掉简短但影响结果的补充和散会前的安排。"
        case .general:
            "先写会议结论、决议和承诺。按议题说明最终定了什么、为什么、还有什么待确认。交代适用范围、例外和跨团队交接条件。区分讨论中的提议与最终决定，写清下一次检查节点。"
        case .standup:
            "先概括团队进度，再按发言人归纳已完成、进行中和下一步工作。写清卡点、影响范围、所需依赖及谁承诺协助。已完成的工作不再列为待办，提出阻塞的人不一定负责解决。"
        case .oneOnOne:
            "分别记录双方表达的目标、反馈及具体事例、需要的支持和约定的跟进。区分谁提出需求、谁承诺帮助，保留复盘时间与衡量标准。区分个人愿望与承诺，不推断动机、情绪或绩效等级。"
        case .interview:
            "围绕访谈主题，把关键提问、受访者的回答、具体例子、结果及适用条件放在一起。区分亲身经历与提问者的假设。仅将仍缺证据或未回答的重要问题列为待解决问题，不推断性格或给人打分。"
        case .brainstorm:
            "先交代要解决的问题与约束。归纳相近想法，保留不同方案、取舍、异议和待验证假设。点子归入重点，只有明确采纳的方案才算决议。对已约定的实验写清验证目标和成功标准，不能把赞同当作执行承诺。"
        case .project:
            "说明项目目标、里程碑和当前是否具备交付条件。比较备选方案、取舍依据、否决原因及范围变更。保留接口、字段名、业务规则、边界情况和验收标准。写清依赖、阻塞、交付影响、应对措施及验证人，区分已通过与待拍板的内容。"
        case .lecture:
            "按知识之间的逻辑关系解释核心观点。保留定义、方法步骤、公式、实例、例外和易错点。听众已获回答的问题与答案一同归入重点，只把实际布置的任务作为后续行动，不自行编写练习题。"
        case .sales:
            "区分客户的现状、痛点、期望、异议和决策标准与我方回应。保留明确的预算、时间和审批限制。分清双方承诺，勿将需求、估算或意向写成已承诺交付或已成交。写清约定的交付物和下次联系安排。"
        case .custom:
            "按用户指定的重点、术语、详略和顺序整理。若未指定，优先提炼结论和未完成的工作。遵守下方的证据和输出格式要求。"
        }
    }

    private var englishFocus: String {
        switch self {
        case .automatic:
            """
            Decide what matters from the conversation itself. Adapt the overview to the purpose of each major thread.
            For working discussions lead with outcomes and commitments. For exploratory discussions explain what
            was learned and what remains uncertain. Give short but consequential exchanges their proper weight.
            """
        case .general:
            """
            Lead with outcomes, decisions and commitments. For each agenda item explain what changed, why,
            and what still needs attention. Preserve scope, exceptions and handoffs between teams. End with the
            next checkpoint if agreed. Separate a final choice from suggestions raised along the way.
            """
        case .standup:
            """
            Give a short team status, then group related updates by speaker within each kind. Distinguish completed
            work, work in progress and the next concrete step. Capture blockers, affected work, dependencies and
            who offered help. Do not reopen completed tasks or assign a blocker to the person reporting it.
            """
        case .oneOnOne:
            """
            Capture each person's stated goals, concrete feedback and examples, requests for support and agreed
            follow-ups. Preserve who asked, who offered help, and any review date or success criterion. Separate
            personal aspirations from commitments. Do not infer motives, emotions or performance ratings.
            """
        case .interview:
            """
            Organize by interview topic. Pair each important question with the respondent's actual answer,
            supporting example, result or qualification as a topic. Distinguish first-hand evidence from the
            interviewer's assumptions. Keep only unanswered gaps as questions. Do not rate people or infer traits.
            """
        case .brainstorm:
            """
            Start with the problem and constraints. Group related ideas, retaining distinct alternatives, tradeoffs,
            dissent and untested assumptions. Use topics for ideas and decisions only for explicit selections.
            Capture agreed experiments, what they test and how success will be judged. Enthusiasm alone is not a plan.
            """
        case .project:
            """
            State the project goal, current milestone and readiness. Compare alternatives, rationale, rejected
            options and scope changes. Preserve interfaces, field names, rules, edge cases and acceptance criteria.
            Capture dependencies, blockers, impact on delivery, mitigations and who will verify each agreed change.
            Separate approved scope from proposals awaiting sign-off.
            """
        case .lecture:
            """
            Explain the central idea and how the concepts build on one another. Preserve definitions, methods,
            ordered steps, formulas, examples, exceptions and common mistakes. Pair audience questions with answers
            under topics. Only record actual assignments as actions. Do not invent revision questions or homework.
            """
        case .sales:
            """
            Distinguish the customer's current process, pain points, desired outcomes, objections and buying criteria
            from the team's responses. Keep explicit budget, timing and approval constraints. Attribute promises
            to the correct side. A feature request, estimate or expression of interest is not a delivery commitment
            or closed deal. Capture agreed deliverables and the next contact.
            """
        case .custom:
            """
            Apply the user's requested focus, terminology, level of detail and ordering to the supported content.
            If no specific focus is given, prioritize outcomes and open work. Keep the evidence and JSON rules below.
            """
        }
    }
}

extension RecapOptions {
    func prompt(rules: String, title: Bool, compact: Bool = false) -> String {
        let writing = language.nonEmpty.map { "Write in \($0.prefix(80))." } ?? "Use the meeting's language."
        let focus = focusOverride?.nonEmpty.map { String($0.prefix(1200)) } ?? template.focus
        let preference = template == .custom && focusOverride == nil ? custom.trimmed.prefix(1200) : ""
        let titleKey = title ? #""title":"<meeting topic>","# : ""
        let titleRule = title ? """
        Give the whole meeting a short, specific title in the summary language, ideally 4–12 words or 8–24 Chinese characters.
        Name the main topic or outcome. Omit speaker codes, personal names, formatting, and prefixes. If unclear, omit title.
        """ : ""
        let guidance = compact ? """
        Review all five kinds. Include explicit agreements, concrete open actions, unresolved questions,
        key facts and risks with impacts. Omit filler, duplicates and cancelled work. Use exact speaker
        codes only for stated owners, [[pN]] for references and @[[pN]] for handoffs. Cite the original
        line number, not a time. Give only explicit action deadlines. Use null for unknown fields.
        """ : """
        Write a concise overview for someone who missed the conversation. Synthesize across speakers. Keep exact
        technical terms, numbers and conditions. Cut filler, boilerplate and repetition. Use natural, specific prose.

        Review the entire input, including closing remarks, for all five kinds. Keep each distinct material point
        in its best category. Do not fill quotas, invent missing facts or copy the overview. Empty kinds are fine.
        - decision: an explicit agreement or final choice, with scope, rationale and exceptions when given.
        - action: one checkable deliverable per item. Start with the verb and object. Keep prerequisites, handoffs
          and completion criteria. Split independent tasks. Exclude vague suggestions, completed or cancelled work.
        - question: a consequential issue still unanswered at the end. State exactly what needs clarification.
          Omit rhetorical, answered and superseded questions.
        - topic: a key fact, constraint, explanation or alternative with its significance, not just a heading.
        - risk: a concrete concern raised, its trigger and likely impact, plus any stated mitigation. Do not speculate.

        Attribute carefully. "I'll do it" can identify the speaker as owner. A requester, reviewer or person being
        notified is not automatically the owner. Use a single exact speaker code only for an explicit assignment
        or commitment, otherwise null. Keep the owner's name out of the body when the owner field already shows it.
        Only set due for an action with an explicit deadline. Preserve relative dates verbatim. Keep conditions
        such as waiting for a list in the body. Never invent a date or use a placeholder.
        Use [[pN]] in prose to link relevant speakers. Use @[[pN]] for an explicit handoff, review or notification.
        Replace pN with an exact supplied code. Never merge, renumber or guess identities. If only a name is spoken,
        quote that exact name in double brackets instead of guessing a code. Do not add a participant list.
        Transcript lines start with a global line number, speaker code and time. Cite the strongest supporting line
        for every item, preferably the final agreement or direct commitment. Use the original integer, never a time,
        speaker number or section number. Use null if there is no supporting line, including notes or audio alone.
        Check for missed commitments, later reversals, duplicate items and incorrect owners before returning JSON.
        """
        return """
        \(rules)
        \(writing) \(focus)
        \(preference)
        \(titleRule)
        \(guidance)
        Return only JSON. Kinds: decision, action, question, topic, risk. The items array may be empty.
        {\(titleKey)"overview":"<summary>","items":[{"kind":"<kind>","body":"<text>","owner":null,"line":null,"due":null}]}
        """
    }
}
