import XCTest

final class QuestionLabelTests: XCTestCase {
    private func parse(_ s: String) -> [String?]? {
        QuestionLabel.parse(s).map { [$0.main, $0.sub] }
    }

    func testMainQuestionOnly() {
        XCTAssertEqual(parse("1"), ["1", nil])
        XCTAssertEqual(parse("12"), ["12", nil])
        XCTAssertEqual(parse("3."), ["3", nil])
        XCTAssertEqual(parse(" 4 "), ["4", nil])
        XCTAssertEqual(parse("07"), ["7", nil])
    }

    func testParenthesizedSubparts() {
        XCTAssertEqual(parse("1(a)"), ["1", "(a)"])
        XCTAssertEqual(parse("3(b)(ii)"), ["3", "(b)(ii)"])
        XCTAssertEqual(parse("3(b) (ii)"), ["3", "(b)(ii)"])
        XCTAssertEqual(parse("2(1)"), ["2", "(1)"])
        XCTAssertEqual(parse("10 (c)"), ["10", "(c)"])
        XCTAssertEqual(parse("1(A)"), ["1", "(A)"])
        XCTAssertEqual(parse("2(iv)"), ["2", "(iv)"])
    }

    func testBareSubparts() {
        XCTAssertEqual(parse("1a"), ["1", "a"])
        XCTAssertEqual(parse("1.a"), ["1", "a"])
        XCTAssertEqual(parse("1 a)"), ["1", "a"])
        XCTAssertEqual(parse("1-a"), ["1", "a"])
        XCTAssertEqual(parse("1a)"), ["1", "a"])
        XCTAssertEqual(parse("1. a."), ["1", "a"])
        XCTAssertEqual(parse("3b(ii)"), ["3", "b(ii)"])
        XCTAssertEqual(parse("1.2"), ["1", "2"])
    }

    func testChineseStyles() {
        XCTAssertEqual(parse("2(1)"), ["2", "(1)"])
        XCTAssertEqual(parse("2（1）"), ["2", "(1)"])
        XCTAssertEqual(parse("第2题(1)"), ["2", "(1)"])
        XCTAssertEqual(parse("第2题"), ["2", nil])
        XCTAssertEqual(parse("第二题（3）"), ["2", "(3)"])
        XCTAssertEqual(parse("二(1)"), ["2", "(1)"])
        XCTAssertEqual(parse("二、(1)"), ["2", "(1)"])
        XCTAssertEqual(parse("十二(2)"), ["12", "(2)"])
        XCTAssertEqual(parse("二十"), ["20", nil])
    }

    func testRejectsOtherText() {
        for s in ["", "Q1", "abc", "1ab", "1 (see figure)", "(a)", "1(a", "1(abc)", "1(a)2", "1234", "第题", "〇", "十十"] {
            XCTAssertNil(QuestionLabel.parse(s), s)
        }
    }

    // MARK: Grouping

    func testGroupsSubpartsByMainQuestion() throws {
        let g = try XCTUnwrap(QuestionGrouping.groups(labels: ["1(a)", "1(b)", "2(a)", "2(b)"]))
        XCTAssertEqual(g, [QuestionGroup(main: "1", items: [0, 1], subs: ["(a)", "(b)"]),
                           QuestionGroup(main: "2", items: [2, 3], subs: ["(a)", "(b)"])])
    }

    func testMixedSingleAndMultipartQuestions() throws {
        let g = try XCTUnwrap(QuestionGrouping.groups(labels: ["1", "2a", "2b", "3"]))
        XCTAssertEqual(g.map(\.main), ["1", "2", "3"])
        XCTAssertEqual(g[0].subs, [nil])
        XCTAssertEqual(g[1].items, [1, 2])
        // A stem answered on its own, then its subparts.
        let stem = try XCTUnwrap(QuestionGrouping.groups(labels: ["1", "1(a)", "1(b)"]))
        XCTAssertEqual(stem, [QuestionGroup(main: "1", items: [0, 1, 2], subs: [nil, "(a)", "(b)"])])
    }

    func testFlatWhenNothingToGroup() {
        XCTAssertNil(QuestionGrouping.groups(labels: ["1", "2", "3"]), "single-level answers stay as they are")
        XCTAssertNil(QuestionGrouping.groups(labels: ["1(a)", "2(a)"]), "no main question has two subparts")
        XCTAssertNil(QuestionGrouping.groups(labels: ["1(a)"]))
        XCTAssertNil(QuestionGrouping.groups(labels: ["1(a)", "1(b)", nil]), "an unlabeled item")
        XCTAssertNil(QuestionGrouping.groups(labels: ["1(a)", "1(b)", "Bonus"]), "a label that does not parse")
        XCTAssertNil(QuestionGrouping.groups(labels: ["1(a)", "2(a)", "1(b)"]), "main question split apart")
        XCTAssertNil(QuestionGrouping.groups(labels: ["1(a)", "1(b)", "1"]), "main question after its subparts")
    }
}
