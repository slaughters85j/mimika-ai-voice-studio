//
//  TextNormalizerContextTests.swift
//  mimika-ai-voice-studioTests
//
//  Words that look like a unit, an abbreviation or a technical term but mean something else. Each row is what the user types and what the voice should be given. Every rule has a row for the everyday reading and a row that proves the original meaning still works.

import XCTest
@testable import mimika_ai_voice_studio

final class TextNormalizerContextTests: XCTestCase {

    private func check(_ rows: [(String, String)], line: UInt = #line) {
        for (typed, spoken) in rows {
            XCTAssertEqual(TextNormalizer.normalize(typed), spoken, "Typed: \(typed)", line: line)
        }
    }

    // MARK: - Abbreviations

    func test_abbreviationsThatAreAlsoWords() {
        check([
            ("The answer is no. Unless you want to explain.", "The answer is no. Unless you want to explain."),
            ("Look at item no. 12 first.", "Look at item number twelve first."),
            ("Look at No.5 first.", "Look at number five first."),
            ("Thanks, Max. See you soon.", "Thanks, Max. See you soon."),
            ("Set a max. of 20 people.", "Set a maximum of twenty people."),
            ("Say hi to Jan. She missed you.", "Say hi to Jan. She missed you."),
            ("We met on Jan. 5 in the snow.", "We met on January fifth in the snow."),
            ("It opened in Jan. and closed in Mar. of that year.", "It opened in January and closed in March of that year."),
            ("Wait 5 min. before you eat.", "Wait five minutes before you eat."),
            ("It took 5 ms. Then it stopped.", "It took five milliseconds. Then it stopped."),
            ("Ask Ms. Smith about it.", "Ask Miss Smith about it."),
            ("Use Rev. 2 of the plan.", "Use revision two of the plan."),
            ("Ask Rev. Jones about it.", "Ask Reverend Jones about it."),
            ("Visit example.co.uk today.", "Visit example.co.uk today."),
            ("He has MS. It is hard.", "He has M.S. It is hard."),
            ("Col. Klink met Gen. Lee.", "Colonel Klink met General Lee."),
            ("Mt. Everest is in Fig. 3 of the book.", "Mount Everest is in figure three of the book."),
        ])
    }

    func test_streetsSaintsAndDoctors() {
        check([
            ("I live at 12 Main St. in town.", "I live at twelve Main Street in town."),
            ("She lives at 40 Oak Dr. Come by.", "She lives at forty Oak Drive. Come by."),
            ("We flew to St. Louis with Dr. Smith.", "We flew to Saint Louis with Doctor Smith."),
        ])
    }

    func test_etcKeepsTheSentenceBreak() {
        check([
            ("We packed food, water, etc. Then we left.", "We packed food, water, etcetera. Then we left."),
            ("Food, water, etc. are packed.", "Food, water, etcetera are packed."),
        ])
    }

    // MARK: - Units with no number

    func test_unitsThatAreAlsoWords() {
        check([
            ("Um, I think so.", "Um, I think so."),
            ("Mm-hmm, that is good.", "Uh-huh, that is good."),
            ("Well, mhm, I guess.", "Well, uh-huh, I guess."),
            ("Mm, that is good.", "Mm, that is good."),
            ("Ma, where is my hat?", "Ma, where is my hat?"),
            ("She is a great gal.", "She is a great gal."),
            ("We watched the Wizard of Oz.", "We watched the Wizard of Oz."),
            ("Ms Smith is here.", "Ms Smith is here."),
            ("It is measured in mm, not in gal.", "It is measured in millimeters, not in gallons."),
            ("The delay is in ms.", "The delay is in milliseconds."),
        ])
    }

    func test_initialsThatAreAlsoUnits() {
        check([
            ("This is a Core ML conversion test.", "This is a Core M.L. conversion test."),
            ("I love Core ML.", "I love Core M.L."),
            ("I need cash from the ATM.", "I need cash from the A.T.M."),
            ("Open it in MS Word.", "Open it in M.S. Word."),
            ("Add 5 ml of water.", "Add five milliliters of water."),
        ])
    }

    // MARK: - Numbers with units

    func test_numberBeforeAWordThatLooksLikeAUnit() {
        check([
            ("She was born in 1985 in Ohio.", "She was born in nineteen eighty-five in Ohio."),
            ("I have 5 in my bag.", "I have five in my bag."),
            ("About 1 in 5 people agree.", "About one in five people agree."),
            ("The shelf is 5 in wide.", "The shelf is five inches wide."),
            ("The shelf is 5 in. by 7 in.", "The shelf is five inches by seven inches."),
            ("There are 50 US states.", "There are fifty U.S. states."),
            ("It was 1 v 1 all night.", "It was one versus one all night."),
            ("I bought 1 PC today.", "I bought one pc today."),
            ("My phone has 5G now.", "My phone has five G now."),
            ("It weighs 5 g total.", "It weighs five grams total."),
            ("We reached 5M users.", "We reached five million users."),
            ("Walk 5 m that way.", "Walk five meters that way."),
            ("The game runs at 60 fps.", "The game runs at sixty frames per second."),
            ("The bullet left at 1200 fps.", "The bullet left at one thousand, two hundred feet per second."),
            ("He is 6 ft 2 in and strong.", "He is six feet two inches and strong."),
            ("He is 5'10\" tall.", "He is five foot ten tall."),
            ("It is a 27 in monitor.", "It is a twenty-seven inch monitor."),
            ("It takes 1 hr 30 min to cook.", "It takes one hour thirty minutes to cook."),
        ])
    }

    func test_clockTimes() {
        check([
            ("Meet me at 5 pm.", "Meet me at five pm."),
            ("Meet me at 3:30 PM.", "Meet me at three thirty pm."),
            ("The bus leaves at 7:05AM sharp.", "The bus leaves at seven oh five A.M. sharp."),
            ("I wake up at 5 am.", "I wake up at five A.M."),
            ("I am 5 today.", "I am five today."),
            ("Lunch is at 12:00 pm today.", "Lunch is at twelve pm today."),
            ("Lunch is at 12:00 today.", "Lunch is at twelve o'clock today."),
            ("The bond is 50 pm long.", "The bond is fifty picometers long."),
            ("The PM approved it.", "The program manager approved it."),
        ])
    }

    // MARK: - Domain terms

    func test_emphasisIsNotATechnicalTerm() {
        check([
            ("Do it only IF you must.", "Do it only if you must."),
            ("I DID tell you.", "I did tell you."),
            ("WHAT DID YOU SEE", "what did you see"),
            ("Tune the IF stage.", "Tune the intermediate frequency stage."),
            ("They sent an SOS.", "They sent an S.O.S."),
            ("The US economy grew.", "The U.S. economy grew."),
            ("PLEASE HELP US NOW", "please help us now"),
            ("Is that IT?", "Is that it?"),
            ("Call the IT department.", "Call the I.T. department."),
            ("They never tell US that.", "They never tell us that."),
            ("Start an IV drip now.", "Start an I.V. drip now."),
            ("The IV team ran it.", "The independent verification team ran it."),
            ("Kirk ran the USS Enterprise.", "Kirk ran the U.S.S. Enterprise."),
            ("AI is here to stay.", "A.I. is here to stay."),
        ])
    }

    // MARK: - Numbers

    func test_slashes() {
        check([
            ("We are open 24/7 here.", "We are open twenty-four seven here."),
            ("She remembers 9/11 well.", "She remembers nine eleven well."),
            ("Split it 50/50 with me.", "Split it fifty fifty with me."),
            ("I give it 10/10 today.", "I give it ten out of ten today."),
            ("Add 2 1/2 cups.", "Add two and one half cups."),
            ("Use 3/4 of it.", "Use three quarters of it."),
            ("Make 3/2 of it.", "Make three halves of it."),
            ("Due on 7/4/2026 at noon.", "Due on July fourth, twenty twenty-six at noon."),
        ])
    }

    func test_monthDays() {
        check([
            ("It was January 5, 2026 then.", "It was January fifth, twenty twenty-six then."),
            ("Come on May 5 at noon.", "Come on May fifth at noon."),
            ("You May 5 times try.", "You May five times try."),
            ("They March 5 miles a day.", "They March five miles a day."),
            ("It was January 2026 then.", "It was January twenty twenty-six then."),
            ("We are open March 1-5 only.", "We are open March first to fifth only."),
        ])
    }

    func test_monthsBeforeACountAreNotDates() {
        check([
            ("In August 30 million people voted.", "In August thirty million people voted."),
            ("Last June 12 students graduated.", "Last June twelve students graduated."),
            ("Give June 5 minutes.", "Give June five minutes."),
            ("Does May 5 work for you?", "Does May fifth work for you?"),
            ("On May 5 she left.", "On May fifth she left."),
            ("The March 4 launch slipped.", "The March fourth launch slipped."),
            ("We are open March 1\u{2013}5 only.", "We are open March first to fifth only."),
            ("Meet me on 3/4.", "Meet me on March fourth."),
        ])
    }

    func test_abbreviationsNearNamesAndSentenceEnds() {
        check([
            ("At 10 AM Dr. Smith will see you.", "At ten A.M. Doctor Smith will see you."),
            ("At 3 PM St. Mary's opens.", "At three pm Saint Mary's opens."),
            ("That was apt. She agreed.", "That was apt. She agreed."),
            ("I live in Apt. 4 now.", "I live in apartment four now."),
            ("I live on Main St. It is quiet.", "I live on Main Street. It is quiet."),
            ("Oak Dr. is closed.", "Oak Drive is closed."),
            ("Mount St. Helens is tall.", "Mount Saint Helens is tall."),
            ("He works at Acme Corp. She does not.", "He works at Acme Corporation. She does not."),
            ("The Acme Corp. Tower fell.", "The Acme Corporation Tower fell."),
            ("The lag was in ms. The fix helped.", "The lag was in milliseconds. The fix helped."),
            ("Give me a min. to think.", "Give me a minute to think."),
            ("I heard the engine rev. Then it died.", "I heard the engine rev. Then it died."),
            ("Go to irs.gov today.", "Go to irs.gov today."),
        ])
    }

    func test_capitalsThatLookLikeUnits() {
        check([
            ("Use a 12V 2A adapter.", "Use a twelve volts 2A adapter."),
            ("We have 3 HR people.", "We have three H.R. people."),
            ("We hired 3 ML engineers.", "We hired three M.L. engineers."),
            ("Add 5 ML of water.", "Add five milliliters of water."),
            ("Add 2 oz. of butter.", "Add two ounces of butter."),
            ("We have 3 in high school.", "We have three in high school."),
            ("I was born in um, Ohio.", "I was born in um, Ohio."),
        ])
    }

    func test_readingsFromTheReview() {
        check([
            ("My IV is leaking.", "My I.V. is leaking."),
            ("It failed at 5:30:15 PM.", "It failed at five thirty fifteen pm."),
            ("Visas for US citizens.", "Visas for U.S. citizens."),
            ("The US GDP grew.", "The U.S. gdp grew."),
            ("He works in IT.", "He works in I.T."),
            ("A 1,000:1 contrast ratio.", "A one thousand to one contrast ratio."),
            ("MM-HMM, sure.", "Uh-huh, sure."),
            ("It costs $99999999999999999999 now.", "It costs $99999999999999999999 now."),
        ])
    }

    func test_romanNumerals() {
        check([
            ("World War II ended.", "World War two ended."),
            ("Louis XIV was king.", "Louis the fourteenth was king."),
            ("Rocky IV was fun.", "Rocky four was fun."),
        ])
    }

    func test_ratiosVersionsAndPhones() {
        check([
            ("The screen is 16:9 now.", "The screen is sixteen to nine now."),
            ("Read John 3:5 aloud.", "Read John three five aloud."),
            ("Version 2.0.1 is out.", "Version two point zero point one is out."),
            ("Call 800-555-1234 now.", "Call eight zero zero, five five five, one two three four now."),
            ("The race took 5:30:15 today.", "The race took five thirty fifteen today."),
            ("Rated 4/5 stars.", "Rated four out of five stars."),
        ])
    }

    func test_thousandsAreNotYears() {
        check([
            ("I have 1,000 reasons.", "I have one thousand reasons."),
            ("I have 1000 reasons.", "I have one thousand reasons."),
            ("There were 2,026 people.", "There were two thousand and twenty-six people."),
            ("It was 2026 already.", "It was twenty twenty-six already."),
            ("This is the 1,000th time.", "This is the one thousandth time."),
        ])
    }

    func test_money() {
        check([
            ("They raised $5M last year.", "They raised five million dollars last year."),
            ("It costs $10K.", "It costs ten thousand dollars."),
            ("It costs $20/month here.", "It costs twenty dollars per month here."),
            ("He won $5 million dollars.", "He won five million dollars."),
            ("It costs £3.50 there.", "It costs three pounds and fifty pence there."),
            ("It costs $1.01 here.", "It costs one dollar and one cent here."),
            ("It costs $1,500.25 here.", "It costs one thousand, five hundred dollars and twenty-five cents here."),
        ])
    }

    func test_signsAndLists() {
        check([
            ("We are #1 again.", "We are number one again."),
            ("I write C++ and C# code.", "I write C plus plus and C sharp code."),
            ("Ask AT&T about R&D.", "Ask A.T. and T about R and D."),
            ("So 2+2=4 here.", "So two plus two equals four here."),
            ("My number is: 7. Got it?", "My number is: seven. Got it?"),
            ("Do this: 1. Sit down.", "Do this: First, Sit down."),
        ])
    }
}
