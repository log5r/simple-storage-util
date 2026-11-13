ObjC.import('Foundation');

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

function run(argv) {
  var source = ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(
    argv[0], $.NSUTF8StringEncoding, null));
  var script = source.match(/<<'JXA'\r?\n([\s\S]*?)\r?\nJXA/);
  assert(script !== null, 'Installer termination script was not found');

  var bundleID = 'com.example.installer-test';
  var passed = [];

  function fixture(specifications) {
    var state = { now: 0, waits: 0, queries: [], requests: [] };
    var apps = specifications.map(function(specification, index) {
      var app = {
        bundleID: specification.bundleID || bundleID,
        active: true,
        exitsAt: null,
        index: index
      };
      Object.defineProperty(app, 'terminated', {
        get: function() {
          if (specification.exitsBeforeRequest) app.active = false;
          return !app.active;
        }
      });
      Object.defineProperty(app, 'forceTerminate', {
        get: function() {
          state.requests.push(index);
          if (specification.exitsDuringRequest) {
            app.active = false;
            return false;
          }
          if (specification.refusesTermination) return false;
          app.exitsAt = state.now + (specification.delay || 0);
          if (app.exitsAt <= state.now) app.active = false;
          return true;
        }
      });
      return app;
    });

    var mock = {
      NSRunningApplication: {
        runningApplicationsWithBundleIdentifier: function(identifier) {
          state.queries.push(identifier);
          var matches = apps.filter(function(app) {
            return app.active && app.bundleID === identifier;
          });
          return {
            // JXA bridges NSArray.count as a string on macOS.
            count: String(matches.length),
            objectAtIndex: function(index) { return matches[index]; }
          };
        }
      },
      NSDate: {
        dateWithTimeIntervalSinceNow: function(seconds) {
          var deadline = state.now + seconds;
          return {
            deadline: deadline,
            get timeIntervalSinceNow() { return deadline - state.now; }
          };
        }
      },
      NSRunLoop: {
        currentRunLoop: {
          runUntilDate: function(date) {
            state.waits += 1;
            assert(state.waits <= 100, 'Termination wait did not stop');
            state.now = date.deadline;
            apps.forEach(function(app) {
              if (app.exitsAt !== null && app.exitsAt <= state.now) app.active = false;
            });
          }
        }
      }
    };
    var execute = new Function('ObjC', '$', script[1] + '\nreturn run;')(
      { import: function() {} }, mock);
    return { state: state, apps: apps, execute: function() { return execute([bundleID]); } };
  }

  var idle = fixture([{ bundleID: 'com.example.unrelated' }]);
  assert(idle.execute() === 'not-running', 'No matching app should require termination');
  assert(idle.state.requests.length === 0 && idle.state.waits === 0,
    'No matching app should cause neither termination nor waiting');
  assert(idle.apps[0].active, 'An unrelated app must remain running');
  passed.push('PASS installer leaves unrelated apps running when the target is absent');

  var multiple = fixture([
    {}, {}, { bundleID: bundleID + '.extension' }, { bundleID: 'com.example.unrelated' }
  ]);
  assert(multiple.execute() === 'terminated', 'Matching instances should terminate');
  assert(multiple.state.requests.join(',') === '0,1',
    'Every matching instance, and only matching instances, should be terminated');
  assert(!multiple.apps[0].active && !multiple.apps[1].active &&
    multiple.apps[2].active && multiple.apps[3].active,
    'Termination must be scoped to the exact bundle identifier');
  assert(multiple.state.queries.every(function(identifier) { return identifier === bundleID; }),
    'Every application query must use the requested bundle identifier');
  passed.push('PASS installer terminates all instances of only the exact bundle ID');

  var asynchronous = fixture([{ delay: 0.3 }, { delay: 0.5 }]);
  assert(asynchronous.execute() === 'terminated', 'Asynchronous termination should succeed');
  assert(asynchronous.state.waits > 0 && asynchronous.state.now >= 0.5 &&
    asynchronous.apps.every(function(app) { return !app.active; }),
    'Installer must advance the run loop and wait for every matching app to exit');
  assert(asynchronous.state.requests.join(',') === '0,1',
    'Each app should receive a single force-termination request');
  passed.push('PASS installer waits for asynchronous application termination');

  var exitedBeforeRequest = fixture([{ exitsBeforeRequest: true }]);
  assert(exitedBeforeRequest.execute() === 'terminated' &&
    exitedBeforeRequest.state.requests.length === 0,
    'An app that has already exited should not receive a termination request');
  var exitedDuringRequest = fixture([{ exitsDuringRequest: true }]);
  assert(exitedDuringRequest.execute() === 'terminated' && !exitedDuringRequest.apps[0].active,
    'A failed request is harmless when the app has already exited');
  passed.push('PASS installer tolerates applications exiting during termination');

  var refusing = fixture([{ refusesTermination: true }]);
  var failure = null;
  try { refusing.execute(); } catch (error) { failure = error; }
  assert(failure !== null, 'An app that cannot terminate must stop installation');
  assert(refusing.apps[0].active && refusing.state.now >= 5 && refusing.state.now < 5.2,
    'Termination failure should use a bounded wait instead of hanging');
  assert(refusing.state.requests.join(',') === '0', 'Termination should not be repeatedly requested');
  passed.push('PASS installer stops after a bounded wait when termination fails');

  return passed.join('\n');
}
